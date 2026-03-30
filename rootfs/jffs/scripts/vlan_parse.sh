#!/bin/sh
# vlan_parse.sh — shared helpers for vlan_rulelist nvram parsing
#
# nvram vlan_rulelist format:
#   <enable>VID>port_isolation>inter_vlan_routing>flags>wired_bitmap>wifi_bitmap>gw_ip/prefix>...>
#
# Records are concatenated; each begins with <N> where N is the enable flag.
# Fields within a record are '>' separated.
#
# Field index (after stripping <N>):
#   1: VID
#   2: port_isolation
#   3: inter_vlan_routing
#   4: flags (FFFF)
#   5: wired_port_bitmap (hex)
#   6: wifi_port_bitmap (hex)
#   7: gateway IP/prefix
#   8-10: DHCP/misc flags

# parse_vlan_rules — emits one "VID wifi_bitmap" line per enabled VLAN record
#
# IMPORTANT: Do NOT pipe into 'while read' here. In ash (busybox sh), the
# while body runs in a subshell and its echo output is silently lost.
# Instead, write the intermediate output to a temp file, then iterate
# with a redirect (while ... done < file).
parse_vlan_rules() {
    local _pvr_tmp="/tmp/.vlan_pvr_$$"
    nvram get vlan_rulelist | tr '<' '\n' | grep -v '^$' > "$_pvr_tmp"

    local _enable vid _pi _ivr _flags _wired wifi _rest
    while IFS='>' read _enable vid _pi _ivr _flags _wired wifi _rest; do
        [ -n "$vid" ] && echo "$vid $wifi"
    done < "$_pvr_tmp"

    rm -f "$_pvr_tmp"
}

# vaps_for_bitmap BITMAP — emits space-separated VAP interface names whose
# bit is set in the hex wifi_port_bitmap.
#
# Interface naming on ASUS/qca_ol:
#   primary BSS  : ath0, ath1, ath2
#   additional BSS index N: ath0NN, ath1NN, ath2NN  (e.g. ath001, ath101)
#
# Primary BSSes (bit 0) use wds_bridge= not bridge=, so they are excluded
# from VLAN management. Only bits 1+ (additional BSSes) are handled.
vaps_for_bitmap() {
    local bitmap="$1"
    # Strip leading zeros; printf converts hex to decimal (POSIX, works in ash)
    local hex=$(echo "$bitmap" | sed 's/^0*//' | grep '.' || echo "0")
    local val=$(printf '%d' "0x${hex}" 2>/dev/null || echo 0)
    local bit=0
    local vaps=""
    while [ $bit -lt 8 ]; do
        if [ $(( val & (1 << bit) )) -ne 0 ] && [ $bit -gt 0 ]; then
            for radio in 0 1 2; do
                vaps="$vaps ath${radio}$(printf '%02d' $bit)"
            done
        fi
        bit=$((bit + 1))
    done
    echo $vaps
}
