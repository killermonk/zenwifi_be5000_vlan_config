#!/bin/bash
# vlan-config.sh — interactive VLAN configuration for ZenWiFi BE5000
#
# Usage: ./vlan-config.sh [primary-node-ip-or-hostname]
#   Default primary node address: 192.168.13.20
#
# Runs locally. SSHes to the primary node to read/write nvram and manage
# VLAN configuration. Requires: bash 4+, ssh in PATH, SSH enabled.
#
# Environment variables:
#   VERBOSE=1     Enable verbose debug output to stderr
#   SSH_USER=...  Router SSH username (default: admin)

set -euo pipefail

# --help / -h
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    cat <<'USAGE'
Usage: ./vlan-config.sh [OPTIONS] [primary-node-ip]

Interactive VLAN configuration for ASUS ZenWiFi BE5000 AiMesh networks.
SSHes to the primary node to read/write nvram and manage per-interface
VLAN bridge assignments across all mesh nodes.

Arguments:
  primary-node-ip       IP or hostname of the primary node (default: 192.168.13.20)

Options:
  -h, --help            Show this help message and exit

Environment variables:
  VERBOSE=1             Enable verbose debug output to stderr
  SSH_USER=<user>       SSH username (default: admin)
  MESH_NODES="ip1 ip2"  Space-separated satellite IPs (or configure via menu)

Menu options (once connected):
  [1] Assign SSID to VLAN       Pick an interface, assign it to a VLAN
  [2] Untag SSID                Remove VLAN from an interface (returns to br0)
  [3] Delete a VLAN             Remove a VLAN from nvram and unassign all interfaces
  [4] Show configured VLANs     List VLANs with gateway info
  [5] Configure AiMesh satellites  Enter satellite IPs, test SSH connectivity
  [6] Deploy scripts to all nodes  Push JFFS scripts to primary + satellites
  [7] Install cron watchdog     Deploy vlan-watchdog + cru job to all nodes
  [a] Apply pending changes     Push config to all nodes and run restart_vlan
  [q] Quit

Examples:
  ./vlan-config.sh                          # Connect to default primary node
  ./vlan-config.sh 10.0.0.1                 # Connect to specific IP
  VERBOSE=1 ./vlan-config.sh                # Enable debug output
  MESH_NODES="10.0.0.2 10.0.0.3" ./vlan-config.sh  # Pre-configure satellites

Notes:
  - VLANs 501, 502, 503 are firmware-managed and cannot be modified
  - All custom VLANs use eth1 exclusively (eth0 is never touched)
  - Requires bash 4+ (runs locally, not on the router)
  - Router must have SSH enabled (Dropbear; scp is not supported)
USAGE
    exit 0
fi

PRIMARY_NODE="${1:-192.168.13.20}"
SSH_USER="${SSH_USER:-admin}"
SSH_OPTS="-o ConnectTimeout=5 -o StrictHostKeyChecking=no -o LogLevel=ERROR"
VERBOSE="${VERBOSE:-0}"

# AiMesh satellite IPs — set via env or configure interactively with menu option [4]
MESH_NODES="${MESH_NODES:-192.168.13.21 192.168.13.22}"

# Directory containing the JFFS scripts to deploy
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)/rootfs/jffs/scripts"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Debug log — only printed when VERBOSE=1; always goes to stderr
dbg() {
    [[ "$VERBOSE" == "1" ]] || return 0
    printf '\033[2m[DBG] %s\033[0m\n' "$*" >&2
}

# Error log — always printed to stderr
err() { printf '\033[31m[ERR] %s\033[0m\n' "$*" >&2; }

# Run a command on the router via SSH; log the command and output in verbose mode.
# Captures stdout and stderr separately — non-zero exit is logged but NOT fatal
# (callers check return code themselves when needed).
r() {
    dbg "ssh ${SSH_USER}@${PRIMARY_NODE} $*"
    local out ssh_err rc=0
    ssh_err=$(mktemp 2>/dev/null || echo /tmp/vlan_ssh_err.$$)
    out=$(ssh $SSH_OPTS "${SSH_USER}@${PRIMARY_NODE}" "$@" 2>"$ssh_err") || rc=$?
    if [[ $rc -ne 0 ]]; then
        local errtxt
        errtxt=$(cat "$ssh_err" 2>/dev/null)
        if [[ -n "$errtxt" ]]; then
            err "SSH command failed (exit $rc): $*"
            err "  ssh stderr: $errtxt"
        else
            # Non-zero exit but no stderr — likely a benign remote exit code
            dbg "SSH exited $rc (no stderr) for: $*"
        fi
        rm -f "$ssh_err"
        # Still emit stdout — command may have produced valid output before failing
        [[ -n "$out" ]] && echo "$out"
        return $rc
    fi
    rm -f "$ssh_err"
    if [[ "$VERBOSE" == "1" && -n "$out" ]]; then
        local preview
        preview=$(echo "$out" | head -5)
        dbg "  → ${preview}"
    fi
    echo "$out"
}

# Print coloured output
red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
bold()  { printf '\033[1m%s\033[0m\n'  "$*"; }
dim()   { printf '\033[2m%s\033[0m\n'  "$*"; }

# Prompt with a default value — reads from /dev/tty so it works inside $()
prompt() {
    local msg="$1" default="${2:-}"
    if [[ -n "$default" ]]; then
        printf '%s [%s]: ' "$msg" "$default" >/dev/tty
    else
        printf '%s: ' "$msg" >/dev/tty
    fi
    local reply
    read -r reply </dev/tty
    echo "${reply:-$default}"
}

# ---------------------------------------------------------------------------
# vlan_rulelist parsing (bash — runs locally, not on router)
#
# Format: <enable>VID>pi>ivr>flags>wired>wifi>gw/pfx>dhcp>dhcp_s>dhcp_n>
# Records are concatenated; each starts with <N>.
# ---------------------------------------------------------------------------

# Parse raw rulelist string into parallel arrays:
#   RULE_ENABLE[], RULE_VID[], RULE_PI[], RULE_IVR[], RULE_FLAGS[],
#   RULE_WIRED[], RULE_WIFI[], RULE_GW[], RULE_DHCP[], RULE_DHCP_S[], RULE_DHCP_N[]
declare -a RULE_ENABLE RULE_VID RULE_PI RULE_IVR RULE_FLAGS \
           RULE_WIRED RULE_WIFI RULE_GW RULE_DHCP RULE_DHCP_S RULE_DHCP_N

parse_rulelist() {
    local raw="$1"
    local i=0
    RULE_ENABLE=(); RULE_VID=(); RULE_PI=(); RULE_IVR=(); RULE_FLAGS=()
    RULE_WIRED=();  RULE_WIFI=(); RULE_GW=(); RULE_DHCP=()
    RULE_DHCP_S=(); RULE_DHCP_N=()

    dbg "parse_rulelist: raw input (first 120 chars): ${raw:0:120}"

    # Split on '<' to isolate records
    while IFS= read -r record; do
        [[ -z "$record" ]] && continue
        IFS='>' read -ra f <<< "$record"
        if [[ ${#f[@]} -lt 8 ]]; then
            dbg "  skipping short record (${#f[@]} fields): $record"
            continue
        fi
        if [[ -z "${f[1]:-}" ]]; then
            dbg "  skipping record with empty VID: $record"
            continue
        fi
        RULE_ENABLE[$i]="${f[0]}"
        RULE_VID[$i]="${f[1]}"
        RULE_PI[$i]="${f[2]:-0}"
        RULE_IVR[$i]="${f[3]:-0}"
        RULE_FLAGS[$i]="${f[4]:-FFFF}"
        RULE_WIRED[$i]="${f[5]:-0000}"
        RULE_WIFI[$i]="${f[6]:-0000}"
        RULE_GW[$i]="${f[7]:-0.0.0.0/0}"
        RULE_DHCP[$i]="${f[8]:-0}"
        RULE_DHCP_S[$i]="${f[9]:-0}"
        RULE_DHCP_N[$i]="${f[10]:-0}"
        dbg "  parsed rule[$i]: VID=${f[1]} enable=${f[0]} wired=${f[5]:-0000} wifi=${f[6]:-0000} gw=${f[7]:-?}"
        (( i++ )) || true
    done <<< "$(echo "$raw" | tr '<' '\n')"

    dbg "parse_rulelist: parsed $i rule(s)"
}

# Serialise arrays back to nvram format
serialize_rulelist() {
    local out=""
    local i
    for (( i=0; i<${#RULE_VID[@]}; i++ )); do
        out+="<${RULE_ENABLE[$i]}>"
        out+="${RULE_VID[$i]}>${RULE_PI[$i]}>${RULE_IVR[$i]}>"
        out+="${RULE_FLAGS[$i]}>${RULE_WIRED[$i]}>${RULE_WIFI[$i]}>"
        out+="${RULE_GW[$i]}>${RULE_DHCP[$i]}>${RULE_DHCP_S[$i]}>"
        out+="${RULE_DHCP_N[$i]}>"
    done
    echo "$out"
}

# ---------------------------------------------------------------------------
# Delete a VLAN — removes it from nvram rulelist, unassigns all interfaces,
# and tears down the bridge + subinterface on all nodes.
# ---------------------------------------------------------------------------
action_delete_vlan() {
    if [[ ${#RULE_VID[@]} -eq 0 ]]; then
        dim "No VLANs configured."
        return 0
    fi

    bold "Select VLAN to delete:"
    local i
    for (( i=0; i<${#RULE_VID[@]}; i++ )); do
        local vid="${RULE_VID[$i]}"
        # Count interfaces assigned to this VLAN
        local count=0
        for iface in "${!IFACE_VLAN[@]}"; do
            [[ "${IFACE_VLAN[$iface]}" == "$vid" ]] && (( count++ )) || true
        done
        local suffix=""
        [[ $count -gt 0 ]] && suffix="  ($count interface(s) assigned)"
        if [[ "$vid" == "501" || "$vid" == "502" || "$vid" == "503" ]]; then
            dim "  [-] VLAN $vid  (gw: ${RULE_GW[$i]})  [firmware-managed]"
        else
            printf '  [%d] VLAN %s  (gw: %s)%s\n' "$(( i+1 ))" "$vid" "${RULE_GW[$i]}" "$suffix"
        fi
    done
    printf '  [0] Cancel\n\n'

    local sel
    sel=$(prompt "Enter number")

    if [[ "$sel" == "0" ]]; then
        return 0
    fi
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( sel < 1 || sel > ${#RULE_VID[@]} )); then
        red "Invalid selection."; return 1
    fi

    local del_idx=$(( sel - 1 ))
    local del_vid="${RULE_VID[$del_idx]}"

    # Block deletion of firmware-managed VLANs
    if [[ "$del_vid" == "501" || "$del_vid" == "502" || "$del_vid" == "503" ]]; then
        red "VLAN $del_vid is firmware-managed and cannot be deleted."
        return 1
    fi

    # Unassign all interfaces from this VLAN
    local untagged=0
    for iface in "${!IFACE_VLAN[@]}"; do
        if [[ "${IFACE_VLAN[$iface]}" == "$del_vid" ]]; then
            unset 'IFACE_VLAN[$iface]'
            dbg "delete_vlan: untagged $iface from VLAN $del_vid"
            (( untagged++ )) || true
        fi
    done
    [[ $untagged -gt 0 ]] && dim "  Untagged $untagged interface(s) from VLAN $del_vid"

    # Remove the rule from the parallel arrays by rebuilding without the deleted index
    local new_enable=() new_vid=() new_pi=() new_ivr=() new_flags=()
    local new_wired=() new_wifi=() new_gw=() new_dhcp=() new_dhcp_s=() new_dhcp_n=()
    for (( i=0; i<${#RULE_VID[@]}; i++ )); do
        [[ $i -eq $del_idx ]] && continue
        new_enable+=("${RULE_ENABLE[$i]}")
        new_vid+=("${RULE_VID[$i]}")
        new_pi+=("${RULE_PI[$i]}")
        new_ivr+=("${RULE_IVR[$i]}")
        new_flags+=("${RULE_FLAGS[$i]}")
        new_wired+=("${RULE_WIRED[$i]}")
        new_wifi+=("${RULE_WIFI[$i]}")
        new_gw+=("${RULE_GW[$i]}")
        new_dhcp+=("${RULE_DHCP[$i]}")
        new_dhcp_s+=("${RULE_DHCP_S[$i]}")
        new_dhcp_n+=("${RULE_DHCP_N[$i]}")
    done
    RULE_ENABLE=("${new_enable[@]+"${new_enable[@]}"}")
    RULE_VID=("${new_vid[@]+"${new_vid[@]}"}")
    RULE_PI=("${new_pi[@]+"${new_pi[@]}"}")
    RULE_IVR=("${new_ivr[@]+"${new_ivr[@]}"}")
    RULE_FLAGS=("${new_flags[@]+"${new_flags[@]}"}")
    RULE_WIRED=("${new_wired[@]+"${new_wired[@]}"}")
    RULE_WIFI=("${new_wifi[@]+"${new_wifi[@]}"}")
    RULE_GW=("${new_gw[@]+"${new_gw[@]}"}")
    RULE_DHCP=("${new_dhcp[@]+"${new_dhcp[@]}"}")
    RULE_DHCP_S=("${new_dhcp_s[@]+"${new_dhcp_s[@]}"}")
    RULE_DHCP_N=("${new_dhcp_n[@]+"${new_dhcp_n[@]}"}")

    green "Deleted VLAN $del_vid"
}

# ---------------------------------------------------------------------------
# Per-interface VLAN map
#
# Stored on the router at /jffs/configs/vlan_iface_map
# Format: IFACE VID (one per line, e.g. "ath003 501")
# ---------------------------------------------------------------------------
declare -A IFACE_VLAN   # key=ath interface name, value=VID (empty = untagged)
IFACE_MAP_PATH="/jffs/configs/vlan_iface_map"

# Fetch the current iface map from the router
fetch_iface_map() {
    IFACE_VLAN=()
    local map_data
    map_data=$(r "cat '$IFACE_MAP_PATH' 2>/dev/null || true")
    if [[ -n "$map_data" ]]; then
        while read -r iface vid rest; do
            [[ -z "$iface" || "$iface" == "#"* ]] && continue
            IFACE_VLAN["$iface"]="$vid"
            dbg "iface_map: $iface → VLAN $vid"
        done <<< "$map_data"
    fi
    dbg "fetch_iface_map: ${#IFACE_VLAN[@]} entries loaded"
}

# Serialize iface map and push to router
push_iface_map() {
    local content=""
    for iface in "${!IFACE_VLAN[@]}"; do
        local vid="${IFACE_VLAN[$iface]}"
        [[ -n "$vid" ]] && content+="${iface} ${vid}"$'\n'
    done
    dbg "push_iface_map: writing ${#IFACE_VLAN[@]} entries"
    # Ensure directory exists, then write the map
    ssh $SSH_OPTS "${SSH_USER}@${1}" \
        "mkdir -p /jffs/configs && cat > '$IFACE_MAP_PATH'" <<< "$content" 2>&1
}

# ---------------------------------------------------------------------------
# wifi_bitmap helpers — used only for nvram compatibility, not for assignments
# ---------------------------------------------------------------------------
bitmap_set() { printf '%04X' $(( (16#${1:-0}) | (1 << $2) )); }
bitmap_clear() { printf '%04X' $(( (16#${1:-0}) & ~(1 << $2) )); }

# Rebuild nvram wifi_bitmap fields from IFACE_VLAN map (best-effort sync)
sync_bitmaps_from_iface_map() {
    # Clear all wifi bitmaps
    local i
    for (( i=0; i<${#RULE_VID[@]}; i++ )); do
        RULE_WIFI[$i]="0000"
    done
    # Set bits based on iface map
    for iface in "${!IFACE_VLAN[@]}"; do
        local vid="${IFACE_VLAN[$iface]}"
        [[ -z "$vid" ]] && continue
        # Extract BSS index from interface name (e.g. ath003 → 3, ath102 → 2)
        local bss="${iface: -1}"
        for (( i=0; i<${#RULE_VID[@]}; i++ )); do
            if [[ "${RULE_VID[$i]}" == "$vid" ]]; then
                RULE_WIFI[$i]=$(bitmap_set "${RULE_WIFI[$i]}" "$bss")
                dbg "sync_bitmaps: VLAN $vid bit $bss set (from $iface) → ${RULE_WIFI[$i]}"
            fi
        done
    done
}

# ---------------------------------------------------------------------------
# SSID discovery
# ---------------------------------------------------------------------------

# Fetch all configured secondary BSS SSIDs from router nvram.
# Returns lines of: IFACE BSS_INDEX RADIO_LABEL SSID
fetch_ssids() {
    # Query all relevant nvram keys in one SSH call
    local nvram_out
    # The remote script's last test may fail (exit 1) if the final SSID is empty.
    # That's benign — we still get valid output on stdout. Suppress set -e.
    nvram_out=$(r "
        for key in wl0.1_ssid wl0.2_ssid wl0.3_ssid wl0.4_ssid \
                   wl1.1_ssid wl1.2_ssid wl1.3_ssid wl1.4_ssid \
                   wl2.1_ssid wl2.2_ssid wl2.3_ssid wl2.4_ssid; do
            val=\$(nvram get \$key 2>/dev/null)
            [ -n \"\$val\" ] && echo \"\$key=\$val\"
        done
        true
    ")

    # Map nvram key → interface name + bss index + radio label
    declare -A key_to_iface=( [wl0.1]=ath001 [wl0.2]=ath002 [wl0.3]=ath003 [wl0.4]=ath004
                               [wl1.1]=ath101 [wl1.2]=ath102 [wl1.3]=ath103 [wl1.4]=ath104
                               [wl2.1]=ath201 [wl2.2]=ath202 [wl2.3]=ath203 [wl2.4]=ath204 )
    declare -A key_to_bss=(   [wl0.1]=1 [wl0.2]=2 [wl0.3]=3 [wl0.4]=4
                               [wl1.1]=1 [wl1.2]=2 [wl1.3]=3 [wl1.4]=4
                               [wl2.1]=1 [wl2.2]=2 [wl2.3]=3 [wl2.4]=4 )
    declare -A key_to_radio=( [wl0.1]='2.4GHz' [wl0.2]='2.4GHz' [wl0.3]='2.4GHz' [wl0.4]='2.4GHz'
                               [wl1.1]='5GHz'   [wl1.2]='5GHz'   [wl1.3]='5GHz'   [wl1.4]='5GHz'
                               [wl2.1]='6GHz'   [wl2.2]='6GHz'   [wl2.3]='6GHz'   [wl2.4]='6GHz' )

    local ssid_count=0
    while IFS='=' read -r key ssid; do
        [[ -z "$key" ]] && continue
        local stem="${key%_ssid}"   # e.g. wl0.1
        local iface="${key_to_iface[$stem]:-}"
        local bss="${key_to_bss[$stem]:-}"
        local radio="${key_to_radio[$stem]:-}"
        if [[ -n "$iface" ]]; then
            dbg "fetch_ssids: $key → iface=$iface bss=$bss radio=$radio ssid='$ssid'"
            echo "$iface $bss $radio $ssid"
            (( ssid_count++ ))
        else
            dbg "fetch_ssids: unknown nvram key '$key' — skipped"
        fi
    done <<< "$nvram_out"
    dbg "fetch_ssids: found $ssid_count configured secondary SSID(s)"
}

# ---------------------------------------------------------------------------
# Display helpers
# ---------------------------------------------------------------------------

# Show current SSID → VLAN mapping
show_current_state() {
    local -n _ssids=$1    # nameref to ssid array (lines from fetch_ssids)
    printf '\n'
    bold "Current SSID → VLAN assignments:"
    printf '  %-10s  %-8s  %-24s  %s\n' "Interface" "Radio" "SSID" "VLAN"
    printf '  %-10s  %-8s  %-24s  %s\n' "─────────" "─────" "────────────────────────" "────"

    while IFS=' ' read -r iface bss radio ssid; do
        local vid="${IFACE_VLAN[$iface]:-}"
        local assigned="Untagged"
        [[ -n "$vid" ]] && assigned="VLAN $vid"
        printf '  %-10s  %-8s  %-24s  %s\n' "$iface" "$radio" "$ssid" "$assigned"
    done <<< "${_ssids}"
    printf '\n'
}

# Show available VLANs
show_vlans() {
    printf '\n'
    bold "Configured VLANs:"
    if [[ ${#RULE_VID[@]} -eq 0 ]]; then
        dim "  (none)"
    else
        local i
        for (( i=0; i<${#RULE_VID[@]}; i++ )); do
            local vid="${RULE_VID[$i]}"
            if [[ "$vid" == "501" || "$vid" == "502" || "$vid" == "503" ]]; then
                dim "  [-] VLAN $vid  (gw: ${RULE_GW[$i]})  [firmware-managed]"
            else
                printf '  [%d] VLAN %s  (gw: %s)\n' "$(( i+1 ))" "$vid" "${RULE_GW[$i]}"
            fi
        done
    fi
    printf '\n'
}

# ---------------------------------------------------------------------------
# Main actions
# ---------------------------------------------------------------------------

# Untag an SSID — remove its VLAN assignment, returning it to br0
action_untag() {
    local ssids="$1"

    # Build list of SSIDs that currently have a VLAN assigned
    local tagged_lines=()
    local tagged_display=()
    while IFS= read -r line; do
        local iface bss radio ssid
        read -r iface bss radio ssid <<< "$line"
        local vid="${IFACE_VLAN[$iface]:-}"
        if [[ -n "$vid" ]]; then
            tagged_lines+=("$line")
            tagged_display+=("$(printf '%-10s  %-8s  %-24s  VLAN %s' "$iface" "($radio)" "$ssid" "$vid")")
        fi
    done <<< "$ssids"

    if [[ ${#tagged_lines[@]} -eq 0 ]]; then
        dim "No SSIDs currently have a VLAN assignment."
        return 0
    fi

    bold "Select SSID to untag:"
    local idx
    for (( idx=0; idx<${#tagged_lines[@]}; idx++ )); do
        printf '  [%d] %s\n' "$(( idx + 1 ))" "${tagged_display[$idx]}"
    done
    printf '  [a] Untag all\n'
    printf '  [0] Cancel\n\n'

    local sel
    sel=$(prompt "Enter number")

    if [[ "$sel" == "0" ]]; then
        return 0
    fi

    local targets=()
    if [[ "$sel" == "a" || "$sel" == "A" ]]; then
        targets=("${tagged_lines[@]}")
    elif [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#tagged_lines[@]} )); then
        targets=("${tagged_lines[$(( sel - 1 ))]}")
    else
        red "Invalid selection."; return 1
    fi

    for line in "${targets[@]}"; do
        local iface bss radio ssid
        read -r iface bss radio ssid <<< "$line"
        unset 'IFACE_VLAN[$iface]'
        dbg "untag: removed $iface from IFACE_VLAN"
        green "Untagged $ssid ($iface) — will return to br0"
    done
}

# Assign an SSID to a VLAN
action_assign() {
    local ssids="$1"

    # --- Select SSID ---
    bold "Select SSID to configure:"
    local idx=1
    declare -a ssid_lines=()
    while IFS= read -r line; do
        ssid_lines+=("$line")
        local iface bss radio ssid
        read -r iface bss radio ssid <<< "$line"
        local cur_vid="${IFACE_VLAN[$iface]:-}"
        local cur_label="Untagged"
        [[ -n "$cur_vid" ]] && cur_label="VLAN $cur_vid"
        printf '  [%d] %-10s  %-8s  %-24s  %s\n' "$idx" "$iface" "($radio)" "$ssid" "$cur_label"
        (( idx++ ))
    done <<< "$ssids"

    local sel
    sel=$(prompt "Enter number")
    if ! [[ "$sel" =~ ^[0-9]+$ ]] || (( sel < 1 || sel > ${#ssid_lines[@]} )); then
        red "Invalid selection."; return 1
    fi

    local chosen_line="${ssid_lines[$(( sel - 1 ))]}"
    local chosen_iface chosen_bss chosen_radio chosen_ssid
    read -r chosen_iface chosen_bss chosen_radio chosen_ssid <<< "$chosen_line"

    # --- Select VLAN ---
    show_vlans
    printf '  [0] Untagged (remove VLAN assignment)\n'
    printf '  [+] Create new VLAN\n\n'

    local vlan_sel
    vlan_sel=$(prompt "Enter number, VLAN ID, or '+'")

    local target_vid=""

    if [[ "$vlan_sel" == "0" ]]; then
        target_vid=""   # unassign
    elif [[ "$vlan_sel" == "+" ]]; then
        target_vid=$(prompt "New VLAN ID (1-4094)")
        if ! [[ "$target_vid" =~ ^[0-9]+$ ]] || (( target_vid < 1 || target_vid > 4094 )); then
            red "Invalid VLAN ID."; return 1
        fi
        if [[ "$target_vid" == "501" || "$target_vid" == "502" || "$target_vid" == "503" ]]; then
            red "VLAN $target_vid is firmware-managed. Use a different VLAN ID."; return 1
        fi
        # Add a new rule entry for this VID
        local new_idx=${#RULE_VID[@]}
        RULE_ENABLE[$new_idx]="1"
        RULE_VID[$new_idx]="$target_vid"
        RULE_PI[$new_idx]="0"
        RULE_IVR[$new_idx]="0"
        RULE_FLAGS[$new_idx]="FFFF"
        RULE_WIRED[$new_idx]="0000"
        RULE_WIFI[$new_idx]="0000"
        RULE_GW[$new_idx]="0.0.0.0/0"
        RULE_DHCP[$new_idx]="0"
        RULE_DHCP_S[$new_idx]="0"
        RULE_DHCP_N[$new_idx]="0"
        green "Created new VLAN $target_vid."
    elif [[ "$vlan_sel" =~ ^[0-9]+$ ]]; then
        # Could be a menu number or a raw VID
        if (( vlan_sel >= 1 && vlan_sel <= ${#RULE_VID[@]} )); then
            target_vid="${RULE_VID[$(( vlan_sel - 1 ))]}"
        else
            # Treat as raw VID — check it exists
            local found=0
            for vid in "${RULE_VID[@]}"; do
                [[ "$vid" == "$vlan_sel" ]] && found=1 && target_vid="$vlan_sel"
            done
            if [[ $found -eq 0 ]]; then
                red "VLAN $vlan_sel not found. Use '+' to create it."; return 1
            fi
        fi
    else
        red "Invalid input."; return 1
    fi

    # --- Update per-interface map ---
    if [[ -n "$target_vid" && ("$target_vid" == "501" || "$target_vid" == "502" || "$target_vid" == "503") ]]; then
        red "VLAN $target_vid is firmware-managed. Cannot assign interfaces to it."; return 1
    fi
    if [[ -n "$target_vid" ]]; then
        IFACE_VLAN["$chosen_iface"]="$target_vid"
        dbg "assign: $chosen_iface → VLAN $target_vid"
        green "Assigned $chosen_ssid ($chosen_iface) → VLAN $target_vid"
    else
        unset 'IFACE_VLAN[$chosen_iface]'
        dbg "assign: $chosen_iface → untagged"
        green "Removed VLAN assignment from $chosen_ssid ($chosen_iface)"
    fi
}

# ---------------------------------------------------------------------------
# AiMesh satellite helpers
# ---------------------------------------------------------------------------

# Push a file to a remote node via SSH cat (Dropbear has no SFTP)
push_file() {
    local host="$1" local_path="$2" remote_path="$3"
    dbg "push_file: $local_path → ${SSH_USER}@${host}:${remote_path}"
    ssh $SSH_OPTS "${SSH_USER}@${host}" "cat > '${remote_path}' && chmod +x '${remote_path}'" < "$local_path" 2>&1
}

# Deploy JFFS scripts to a single node (creates /jffs/configs/ if needed)
deploy_to_node() {
    local host="$1"
    ssh $SSH_OPTS "${SSH_USER}@${host}" "mkdir -p /jffs/configs" 2>/dev/null
    local scripts="vlan_parse.sh vlan-bridges restart_vlan service-event vlan-watchdog"
    local failed=0

    for script in $scripts; do
        local src="${SCRIPT_DIR}/${script}"
        if [[ ! -f "$src" ]]; then
            err "Local file not found: $src"
            (( failed++ )) || true
            continue
        fi
        local out rc=0
        out=$(push_file "$host" "$src" "/jffs/scripts/${script}") || rc=$?
        if [[ $rc -ne 0 ]]; then
            err "Failed to push $script to $host"
            [[ -n "$out" ]] && err "  $out"
            (( failed++ )) || true
        else
            dbg "  deployed $script to $host"
        fi
    done
    return $failed
}

# Sync nvram vlan_rulelist to a node and run restart_vlan
sync_and_apply_node() {
    local host="$1" rulelist="$2"
    local out rc=0
    dbg "sync_and_apply_node: $host"
    out=$(ssh $SSH_OPTS "${SSH_USER}@${host}" \
        "nvram set vlan_rulelist='${rulelist}' && nvram commit && sh /jffs/scripts/restart_vlan" \
        2>&1) || rc=$?
    if [[ $rc -ne 0 ]]; then
        err "apply failed on $host (exit $rc)"
        [[ -n "$out" ]] && err "  $out"
        return $rc
    fi
    if [[ "$VERBOSE" == "1" && -n "$out" ]]; then
        while IFS= read -r line; do dbg "  [$host] $line"; done <<< "$out"
    fi
    return 0
}

# Interactive: configure mesh satellite IPs
action_mesh_config() {
    bold "AiMesh Satellite Configuration"
    if [[ -n "$MESH_NODES" ]]; then
        printf '  Current satellites: %s\n' "$MESH_NODES"
    else
        dim "  No satellites configured yet."
    fi
    printf '\n'
    printf '  Enter satellite IPs separated by spaces (or blank to clear):\n'
    local input
    input=$(prompt "Satellite IPs" "$MESH_NODES")
    MESH_NODES="$input"

    if [[ -z "$MESH_NODES" ]]; then
        dim "Satellite list cleared."
        return 0
    fi

    # Test connectivity to each
    local valid=""
    for host in $MESH_NODES; do
        printf '  Testing %s... ' "$host"
        if ssh $SSH_OPTS "${SSH_USER}@${host}" "true" 2>/dev/null; then
            green "OK"
            valid="${valid:+$valid }$host"
        else
            red "FAILED"
        fi
    done
    MESH_NODES="$valid"
    if [[ -n "$MESH_NODES" ]]; then
        green "Active satellites: $MESH_NODES"
    else
        red "No reachable satellites."
    fi
}

# Deploy scripts to primary and all satellites
action_deploy_all() {
    if [[ ! -d "$SCRIPT_DIR" ]]; then
        err "Script directory not found: $SCRIPT_DIR"
        err "Run this script from the workspace root."
        return 1
    fi

    bold "Deploying scripts to all nodes..."

    # Primary
    printf '  %s (primary): ' "$PRIMARY_NODE"
    if deploy_to_node "$PRIMARY_NODE"; then
        green "OK"
    else
        red "FAILED"
    fi

    # Satellites
    if [[ -n "$MESH_NODES" ]]; then
        for host in $MESH_NODES; do
            printf '  %s (satellite): ' "$host"
            if deploy_to_node "$host"; then
                green "OK"
            else
                red "FAILED"
            fi
        done
    else
        dim "  No satellites configured — use option [5] to add them."
    fi
}

# Install cron watchdog on a single node
install_watchdog_on_node() {
    local host="$1"
    local src="${SCRIPT_DIR}/vlan-watchdog"
    local rc=0

    # Push the watchdog script
    if [[ -f "$src" ]]; then
        push_file "$host" "$src" "/jffs/scripts/vlan-watchdog" >/dev/null 2>&1 || rc=$?
        if [[ $rc -ne 0 ]]; then
            err "Failed to push vlan-watchdog to $host"
            return 1
        fi
    else
        err "Local file not found: $src"
        return 1
    fi

    # Install the cru job and create services-start for boot persistence
    local out
    out=$(ssh $SSH_OPTS "${SSH_USER}@${host}" "
        cru a vlan-watchdog '* * * * * /jffs/scripts/vlan-watchdog'

        # Create or update services-start for boot persistence
        if [ ! -f /jffs/scripts/services-start ]; then
            printf '#!/bin/sh\n' > /jffs/scripts/services-start
            chmod +x /jffs/scripts/services-start
        fi

        # Add watchdog cru line if not already present
        if ! grep -q 'vlan-watchdog' /jffs/scripts/services-start 2>/dev/null; then
            echo 'cru a vlan-watchdog \"* * * * * /jffs/scripts/vlan-watchdog\"' >> /jffs/scripts/services-start
        fi

        # Add vlan-bridges start if not already present
        if ! grep -q 'vlan-bridges' /jffs/scripts/services-start 2>/dev/null; then
            echo 'sh /jffs/scripts/vlan-bridges start' >> /jffs/scripts/services-start
        fi

        # Verify
        cru l | grep vlan-watchdog
    " 2>&1) || rc=$?

    if [[ $rc -ne 0 ]]; then
        err "Failed to install cron job on $host"
        [[ -n "$out" ]] && err "  $out"
        return 1
    fi
    dbg "  watchdog installed on $host: $out"
    return 0
}

# Install cron watchdog on primary and all satellites
action_install_watchdog() {
    bold "Installing VLAN watchdog cron job..."

    if [[ ! -d "$SCRIPT_DIR" ]]; then
        err "Script directory not found: $SCRIPT_DIR"
        err "Run this script from the workspace root."
        return 1
    fi

    # Primary node
    printf '  %s (primary): ' "$PRIMARY_NODE"
    if install_watchdog_on_node "$PRIMARY_NODE"; then
        green "OK"
    else
        red "FAILED"
    fi

    # Satellites
    if [[ -n "$MESH_NODES" ]]; then
        for host in $MESH_NODES; do
            printf '  %s (satellite): ' "$host"
            if install_watchdog_on_node "$host"; then
                green "OK"
            else
                red "FAILED"
            fi
        done
    else
        dim "  No satellites configured — skipped. Use option [5] to add them."
    fi

    printf '\n'
    dim "The watchdog runs every minute and only acts when a bridge mismatch is detected."
    dim "It also writes to /jffs/scripts/services-start for boot persistence."
}

# ---------------------------------------------------------------------------
# Apply changes to router
# ---------------------------------------------------------------------------
apply_changes() {
    # Sync per-interface map back to nvram bitmaps (best-effort compatibility)
    sync_bitmaps_from_iface_map

    local new_rulelist
    new_rulelist=$(serialize_rulelist)

    dbg "serialized vlan_rulelist: $new_rulelist"

    bold "Applying changes to primary ($PRIMARY_NODE)..."

    # 1. Push iface map file
    local rc=0
    push_iface_map "$PRIMARY_NODE" || rc=$?
    if [[ $rc -ne 0 ]]; then
        err "failed to push iface map to $PRIMARY_NODE"
        return $rc
    fi
    dbg "iface map pushed to $PRIMARY_NODE"

    # 2. Write nvram and trigger restart_vlan
    local apply_out
    rc=0
    apply_out=$(ssh $SSH_OPTS "${SSH_USER}@${PRIMARY_NODE}" \
        "nvram set vlan_rulelist='${new_rulelist}' && nvram commit && sh /jffs/scripts/restart_vlan" \
        2>&1) || rc=$?

    if [[ $rc -ne 0 ]]; then
        err "apply failed on $PRIMARY_NODE (exit $rc)"
        [[ -n "$apply_out" ]] && err "  router output:\n$apply_out"
        return $rc
    fi

    if [[ "$VERBOSE" == "1" && -n "$apply_out" ]]; then
        while IFS= read -r line; do dbg "  [$PRIMARY_NODE] $line"; done <<< "$apply_out"
    fi

    green "Primary ($PRIMARY_NODE): changes applied."

    # Sync to AiMesh satellites if configured
    if [[ -n "$MESH_NODES" ]]; then
        bold "Syncing to AiMesh satellites..."
        for host in $MESH_NODES; do
            printf '  %s: ' "$host"
            # Push iface map + nvram + restart_vlan
            local sat_rc=0
            push_iface_map "$host" 2>/dev/null || sat_rc=$?
            if [[ $sat_rc -ne 0 ]]; then
                red "FAILED (iface map)"
                continue
            fi
            if sync_and_apply_node "$host" "$new_rulelist"; then
                green "OK"
            else
                red "FAILED (apply)"
            fi
        done
    fi

    dim "Verify with: brctl show; grep ^bridge= /tmp/etc/Wireless/conf/hostapd_ath*.conf"
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
main() {
    printf '\n'
    bold "═══════════════════════════════════════"
    bold " ZenWiFi BE5000 — VLAN Configuration  "
    bold "═══════════════════════════════════════"
    printf '\n'
    printf 'Primary node: %s\n\n' "$PRIMARY_NODE"

    # Test connectivity
    dbg "Testing SSH connectivity to ${SSH_USER}@${PRIMARY_NODE}..."
    if ! ssh $SSH_OPTS "${SSH_USER}@${PRIMARY_NODE}" "true" 2>/tmp/vlan_ssh_err; then
        red "Cannot connect to primary node at $PRIMARY_NODE."
        local ssh_err
        ssh_err=$(cat /tmp/vlan_ssh_err 2>/dev/null)
        [[ -n "$ssh_err" ]] && err "  SSH error: $ssh_err"
        rm -f /tmp/vlan_ssh_err
        printf 'Usage: %s [router-ip]\n' "$0"
        exit 1
    fi
    rm -f /tmp/vlan_ssh_err
    dbg "SSH connection OK"

    # Fetch state from router
    printf 'Fetching router state...\n'
    local raw_rulelist
    dbg "Fetching nvram vlan_rulelist..."
    raw_rulelist=$(r "nvram get vlan_rulelist")
    if [[ -z "$raw_rulelist" ]]; then
        dbg "vlan_rulelist is empty — no VLANs configured yet"
    fi
    parse_rulelist "$raw_rulelist"

    dbg "Fetching per-interface VLAN map..."
    fetch_iface_map

    dbg "Fetching secondary SSIDs..."
    local ssids
    ssids=$(fetch_ssids)
    if [[ -z "$ssids" ]]; then
        red "No secondary SSIDs found. Create additional SSIDs in the router UI first."
        exit 1
    fi

    # Track pending (unapplied) changes
    local dirty=0

    # Helper: apply, refresh state, clear dirty flag
    do_apply() {
        apply_changes
        raw_rulelist=$(r "nvram get vlan_rulelist")
        parse_rulelist "$raw_rulelist"
        fetch_iface_map
        ssids=$(fetch_ssids)
        dirty=0
    }

    # Main loop
    while true; do
        show_current_state ssids
        [[ $dirty -eq 1 ]] && red "  * You have unapplied changes *"
        bold "Options:"
        printf '  [1] Assign SSID to VLAN\n'
        printf '  [2] Untag SSID (remove VLAN assignment)\n'
        printf '  [3] Delete a VLAN\n'
        printf '  [4] Show configured VLANs\n'
        printf '  [5] Configure AiMesh satellites'
        [[ -n "$MESH_NODES" ]] && dim " ($MESH_NODES)" || printf '\n'
        printf '  [6] Deploy scripts to all nodes\n'
        printf '  [7] Install cron watchdog on all nodes\n'
        [[ $dirty -eq 1 ]] && printf '  [a] Apply pending changes\n'
        printf '  [q] Quit without applying\n\n'

        local choice
        choice=$(prompt "Choice")

        case "$choice" in
            1)
                action_assign "$ssids"
                dirty=1
                ;;
            2)
                action_untag "$ssids"
                dirty=1
                ;;
            3)
                action_delete_vlan
                dirty=1
                ;;
            4) show_vlans ;;
            5) action_mesh_config ;;
            6) action_deploy_all ;;
            7) action_install_watchdog ;;
            a|A)
                if [[ $dirty -eq 1 ]]; then
                    do_apply
                else
                    dim "No pending changes."
                fi
                ;;
            q|Q)
                if [[ $dirty -eq 1 ]]; then
                    printf '\n'
                    local confirm
                    confirm=$(prompt "You have unapplied changes. Apply before quitting? [y/n]" "y")
                    if [[ "$confirm" =~ ^[Yy]$ ]]; then
                        do_apply
                    fi
                fi
                printf '\nExited.\n\n'
                exit 0
                ;;
            *) red "Unknown option." ;;
        esac
    done
}

main
