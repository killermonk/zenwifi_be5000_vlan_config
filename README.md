# ZenWiFi BE5000 — VLAN Implementation Plan

## Firmware Analysis Summary

| Property | Value |
|----------|-------|
| File | ZenWiFi_BE5000_3.0.0.6_102_58138-gb7010a2_503-g72f3d_Q7PA.trx |
| Image format | u-boot uImage, LZMA-compressed |
| SoC | Qualcomm IPQ5332 (ARM 32-bit) |
| Kernel | Linux 5.4.213 (OpenWrt GCC 7.5.0) |
| Build date | Wed Oct 8 20:02:20 CST 2025 |
| Load/Entry address | 0x40008000 |
| Switch interface | swconfig (NOT DSA) |
| PHY | QCA808X (2.5G Qualcomm Atheros) |
| Wi-Fi driver | qca_ol (full offload, Q6 WCSS via remoteproc) — NOT ath12k/mac80211 |
| Acceleration | Qualcomm PPE (Packet Processing Engine) + EDMA + NSS |

---

## Scope

The device is deployed as a **pure wireless access point** with a single ethernet
uplink to an upstream managed switch. The goal is to tag wireless client traffic
per SSID with 802.1Q VLAN IDs so the upstream switch receives correctly tagged
trunk frames.

**swconfig is NOT needed.** 802.1Q tagging happens on the Linux CPU side via the
8021q stack. The internal switch passes tagged frames through transparently.

### Network Topology

```
[Managed Switch]
     ├── trunk ──► [Primary BE5000]     (eth0 = WAN/LAN, eth1 = uplink for custom VLANs)
     ├── trunk ──► [Satellite 1]        (eth1 = uplink, eth0 exists but is DOWN)
     ├── trunk ──► [Satellite 2]        (eth1 = uplink, eth0 exists but is DOWN)
     └── trunk ──► [Satellite 3]        (eth1 = uplink, eth0 exists but is DOWN)
```

All nodes are AiMesh members with **wired backhaul** to the managed switch.

---

## Wi-Fi Driver Constraints

The BE5000 uses `qca_ol` (Wi-Fi runs on Qualcomm Q6 WCSS DSP via remoteproc).
It does NOT use mac80211/ath12k.

- `vlan_id=` + `vlan_file=` in hostapd calls `mac80211_ops->add_vlan` —
  **not implemented in qca_ol — silent failure / EOPNOTSUPP**
- Must use `bridge=br-vlanXX` per BSS instead — driver-agnostic, works at
  the netdev/bridge level
- Interface names use `ath` prefix: `ath0`, `ath1`, `ath2` (primary BSS per radio),
  `ath001`, `ath101`, `ath201` (additional BSSes, up to index 4)
- Primary BSSes use `wds_bridge=` not `bridge=` — must not be modified
- hostapd runs in global socket mode: `-g /var/run/hostapd/global`
- `hostapd_cli -g` is **not supported** by this build (v2.10-devel) —
  interfaces are moved between bridges directly via `brctl delif`/`brctl addif`
- hostapd configs are generated at runtime into `/tmp/etc/Wireless/conf/`
  and regenerated on every wireless restart — patches must be re-applied
  via the JFFS2 `service-event` hook or `vlan-watchdog` cron job (see
  **Persistence** section)

---

## Reserved / Firmware-Managed VLANs

**VLANs 501, 502, and 503 are firmware-managed.** The firmware creates
`eth0.501`, `eth0.502`, `eth0.503` and their corresponding `br-vlan501/502/503`
bridges automatically. These scripts **never touch eth0, eth0.\*, or
br-vlan501/502/503**.

All custom VLAN bridges use **eth1** exclusively.

---

## Packet Path: SSID → 802.1Q Tag on Wire

```
Wireless client (no 802.1Q tag in air)
    ↓
ath003  [VAP for secondary SSID, qca_ol]
    ↓  restart_vlan moves VAP into bridge via brctl addif
br-vlan222  [Linux bridge]
    ↓
eth1.222  [802.1q subinterface — kernel inserts VLAN tag here]
    ↓
eth1  [uplink to managed switch]
    ↓
Upstream switch receives 802.1Q-tagged frame (VLAN 222)
```

---

## nvram vlan_rulelist Format

`nvram get vlan_rulelist` returns records concatenated with `<N>` delimiters:

```
<1>501>0>0>FFFF>0002>0000>192.168.101.1/24>1>0>1>
<1>502>0>0>FFFF>0000>0002>192.168.102.1/24>1>0>1>
<1>503>0>0>FFFF>0000>000000000002>192.168.103.1/24>1>0>1>
```

| Field | Example | Meaning |
|-------|---------|---------|
| 1 | `501` | VLAN ID |
| 2 | `0` | port isolation |
| 3 | `0` | inter-VLAN routing |
| 4 | `FFFF` | reserved/flags |
| 5 | `0002` | wired port bitmap (hex) |
| 6 | `0000` | wifi port bitmap (hex) |
| 7 | `192.168.101.1/24` | gateway IP / prefix |
| 8–10 | `1>0>1` | DHCP / misc flags |

**wifi_port_bitmap**: written by the config script for firmware compatibility
but is NOT the source of truth for interface assignments. The per-interface
map file (`/jffs/configs/vlan_iface_map`) is authoritative — see below.

---

## Per-Interface VLAN Map

Interface-to-VLAN assignments are stored in `/jffs/configs/vlan_iface_map`:

```
ath003 222
ath102 222
ath201 300
```

Each line maps one `ath` interface to a VLAN ID. Interfaces not listed
default to `br0` (untagged). This allows different radios at the same BSS
index to be on different VLANs (e.g. ath003 on VLAN 222 but ath103 untagged).

The file is managed by `vlan-config.sh` and pushed to all nodes (primary +
satellites) on apply.

---

## Delivered Files

### Router scripts (deployed to `/jffs/scripts/`)

| File | Deploy path | Role |
|------|-------------|------|
| `rootfs/jffs/scripts/vlan_parse.sh` | `/jffs/scripts/vlan_parse.sh` | Shared library — parses `vlan_rulelist` nvram format; provides `parse_vlan_rules` (emits `VID wifi_bitmap` lines) and `vaps_for_bitmap` (maps bitmap to interface names). Uses temp file (not pipe-to-while) to avoid ash subshell output loss. `parse_vlan_rules` is used by `restart_vlan` step 2 for bridge creation; `vaps_for_bitmap` is legacy (interface assignments now come from `/jffs/configs/vlan_iface_map`). |
| `rootfs/jffs/scripts/vlan-bridges` | `/jffs/scripts/vlan-bridges` | Boot-time init script — creates `eth1.VID` subinterfaces and `br-vlanVID` bridges for custom VLANs. Skips firmware-managed VLANs 501/502/503. |
| `rootfs/jffs/scripts/restart_vlan` | `/jffs/scripts/restart_vlan` | Apply script — tears down and rebuilds custom VLAN bridges on eth1, reads `/jffs/configs/vlan_iface_map` to move `ath` interfaces between bridges via `brctl`, patches `bridge=` in `/tmp/etc/Wireless/conf/hostapd_athXNN.conf` for persistence. Skips eth0 and VLANs 501/502/503. |
| `rootfs/jffs/scripts/service-event` | `/jffs/scripts/service-event` | ASUS service hook — re-runs `restart_vlan` after `restart wireless` events (2s delay) so bridge assignments survive hostapd config regeneration. Only works if firmware supports JFFS2 user scripts. |
| `rootfs/jffs/scripts/vlan-watchdog` | `/jffs/scripts/vlan-watchdog` | Cron-based fallback — runs every minute via `cru`, checks if any `ath` interface is on the wrong bridge, runs `restart_vlan` only on mismatch. Use when `service-event` is not supported. |

### Configuration file (created by vlan-config.sh)

| File | Deploy path | Role |
|------|-------------|------|
| *(generated)* | `/jffs/configs/vlan_iface_map` | Per-interface VLAN assignments — maps `ath` interfaces to VLAN IDs. Read by `restart_vlan` step 3. |

### Local management script (not deployed to router)

| File | Role |
|------|------|
| `vlan-config.sh` | Interactive bash script run locally. SSHes to the router to read/write nvram and manage the iface map. Supports: assign SSID to VLAN, untag SSID, delete VLAN, show status, configure AiMesh satellites, deploy scripts to all nodes, install cron watchdog. Use `VERBOSE=1` for debug output. |

### Reference only (not deployed)

| File | Role |
|------|------|
| `rootfs/etc/hostapd/hostapd_ath*.conf.template` | Documents the structure ASUS generates into `/tmp/etc/Wireless/conf/` at runtime. Clarifies `wds_bridge=` vs `bridge=` distinction. |
| `rootfs/www/Advanced_VLAN_Content.asp` | Web UI page (currently non-functional — ASUS httpd on stock firmware does not serve from `/jffs/www/`). Use `vlan-config.sh` instead. |

---

## Deployment

The router runs Dropbear v2022.82 which has no SFTP subsystem. `scp` will fail
with `sftp-server: not found`. Use `ssh` with stdin redirection instead.

### Option A: Automated via vlan-config.sh (recommended)

```sh
# 1. Run the config script against the primary node
./vlan-config.sh 192.168.1.1

# 2. Use menu option [5] to configure satellite IPs
# 3. Use menu option [6] to deploy scripts to all nodes (primary + satellites)
# 4. Use menu option [7] to install the cron watchdog on all nodes
# 5. Use menu option [1] to assign SSIDs to VLANs
# 6. Press [a] to apply changes to all nodes
```

### Option B: Manual deployment

#### 1. Copy scripts to each node (primary and each satellite)

```sh
PRIMARY=192.168.1.1
SSH_USER=admin

ssh ${SSH_USER}@${PRIMARY} "mkdir -p /jffs/configs"

for f in rootfs/jffs/scripts/vlan_parse.sh \
         rootfs/jffs/scripts/vlan-bridges \
         rootfs/jffs/scripts/restart_vlan \
         rootfs/jffs/scripts/service-event \
         rootfs/jffs/scripts/vlan-watchdog; do
    ssh ${SSH_USER}@${PRIMARY} "cat > /jffs/scripts/$(basename $f) && chmod +x /jffs/scripts/$(basename $f)" < "$f"
done
```

#### 2. Create the per-interface VLAN map

```sh
ssh ${SSH_USER}@${PRIMARY} "cat > /jffs/configs/vlan_iface_map" << 'EOF'
ath003 222
ath103 222
EOF
```

#### 3. Make scripts executable (if not done in step 1)

```sh
ssh ${SSH_USER}@${PRIMARY} "chmod +x /jffs/scripts/vlan_parse.sh \
    /jffs/scripts/vlan-bridges \
    /jffs/scripts/restart_vlan \
    /jffs/scripts/service-event \
    /jffs/scripts/vlan-watchdog"
```

#### 4. Start VLAN bridges (first run / after reboot)

```sh
ssh ${SSH_USER}@${PRIMARY} "sh /jffs/scripts/vlan-bridges start"
```

#### 5. Apply VLAN→SSID bridge assignments

```sh
ssh ${SSH_USER}@${PRIMARY} "sh /jffs/scripts/restart_vlan"
```

Steps 4 and 5 run automatically on subsequent boots if persistence is
configured — see the **Persistence** section below. Use either the
`service-event` hook or the `vlan-watchdog` cron job depending on firmware
support.

---

## Persistence

There are two mechanisms for keeping VLAN bridge assignments alive. The correct
one depends on whether the firmware supports JFFS2 user scripts.

### Diagnosing JFFS2 script support

```sh
# Check if the nvram flag exists and is enabled
nvram get jffs2_scripts
# Returns "1" if enabled, "0" or empty if not

# Try to enable it (may not work on stock firmware)
nvram set jffs2_scripts=1
nvram commit
reboot

# After reboot, check if it persisted
nvram get jffs2_scripts
```

If `nvram set jffs2_scripts=1` does not persist, also check the web UI:
**Administration → System → Enable JFFS custom scripts and modules**

If neither method works, your firmware does not support user script hooks.
Use the **cron watchdog** approach below instead.

### Option A: service-event hook (Asuswrt-Merlin or stock with JFFS2 scripts)

`/jffs/scripts/service-event` is called by the firmware after service actions
complete. It triggers `restart_vlan` on `restart wireless` events, re-patching
the hostapd configs that ASUS regenerates into `/tmp/` each time and moving
interfaces back to their VLAN bridges.

To also run `vlan-bridges` at every boot, add to `/jffs/scripts/services-start`:

```sh
sh /jffs/scripts/vlan-bridges start
```

### Option B: cron watchdog (stock firmware without JFFS2 script support)

If `service-event` never fires, deploy `vlan-watchdog` — a lightweight script
that runs every minute via `cru` (ASUS cron). It checks whether any `ath`
interface is on the wrong bridge and only runs `restart_vlan` when a mismatch
is detected (no disruption when everything is correct).

```sh
# Install the cron job on each node
cru a vlan-watchdog "* * * * * /jffs/scripts/vlan-watchdog"

# Verify
cru l
```

To persist the cron job across reboots, create `/jffs/scripts/services-start`:

```sh
#!/bin/sh
cru a vlan-watchdog "* * * * * /jffs/scripts/vlan-watchdog"
sh /jffs/scripts/vlan-bridges start
```

If `services-start` also doesn't fire on your firmware, use `vlan-config.sh`
menu option **[7] Install cron watchdog** to set it up on all nodes. The cron
job will need to be re-added manually after each reboot in that case, or via
the router web UI's "Run after boot" field if available under
**Administration → System**.

**Use `vlan-config.sh` menu option [7]** to install the watchdog and cron job
on the primary and all configured satellites automatically.

---

## Verification

1. **Bridge membership** — confirm each VAP is under its VLAN bridge:
   ```sh
   brctl show
   ```

2. **Per-interface map** — confirm the map file matches intent:
   ```sh
   cat /jffs/configs/vlan_iface_map
   ```

3. **hostapd config** — confirm `bridge=` directives are patched:
   ```sh
   grep '^bridge=' /tmp/etc/Wireless/conf/hostapd_ath*.conf
   ```

4. **VLAN subinterfaces** — confirm eth1.VID exists:
   ```sh
   cat /proc/net/vlan/config
   ```

5. **Syslog** — check restart_vlan output:
   ```sh
   cat /tmp/syslog.log | grep restart_vlan
   ```

6. **802.1Q tag on wire** — connect a client to each SSID, generate traffic,
   confirm correct VLAN ID in captures on eth1:
   ```sh
   tcpdump -i eth1 -e vlan
   ```

7. **Cross-SSID isolation** — client on VLAN 222 SSID cannot reach client on
   VLAN 300 SSID (enforced at upstream switch)

---

## Manually Restoring Default VLANs on Satellites

If the default firmware-managed VLANs (501/502/503) were accidentally moved
to eth1, restore them to eth0:

```sh
for vid in 501 502 503; do
    brctl delif "br-vlan${vid}" "eth1.${vid}" 2>/dev/null
    ip link set "eth1.${vid}" down 2>/dev/null
    ip link delete "eth1.${vid}" 2>/dev/null
    ip link add link eth0 name "eth0.${vid}" type vlan id "${vid}" 2>/dev/null
    ip link set "eth0.${vid}" up
    brctl addif "br-vlan${vid}" "eth0.${vid}" 2>/dev/null
done
```

---

## Shell Compatibility Notes (busybox ash)

All router scripts must be POSIX sh compatible (busybox ash):

| Issue | Fix |
|-------|-----|
| `$((16#${hex}))` is bash-only | Use `printf '%d' "0x${hex}"` |
| `pipe \| while read` loses echo output in subshell | Write to temp file, then `while read ... done < file` |
| `declare -A` (associative arrays) | Not available; only used in `vlan-config.sh` which runs locally in bash |
| `bridge` command (iproute2) | Not available; use `brctl show/addbr/delbr/addif/delif` |
| `logread` | Not available; use `cat /tmp/syslog.log` |
| `scp` | Dropbear v2022.82 has no SFTP subsystem; use `ssh ... "cat > /path" < file` |

---

## vlan-config.sh Menu Reference

```
[1] Assign SSID to VLAN      — pick an interface, pick a VLAN (or create new)
[2] Untag SSID                — remove VLAN from an interface (returns to br0)
[3] Delete a VLAN             — remove VLAN from all nodes (unassigns interfaces)
[4] Show configured VLANs     — list VLANs with gateway info
[5] Configure AiMesh satellites — enter satellite IPs, test connectivity
[6] Deploy scripts to all nodes — push all JFFS scripts to primary + satellites
[7] Install cron watchdog     — deploy vlan-watchdog + cru job to all nodes
[a] Apply pending changes     — push iface map + nvram to all nodes, run restart_vlan
[q] Quit
```

Environment variables:
- `VERBOSE=1` — enable debug output to stderr
- `SSH_USER=admin` — SSH username (default: admin)
- `MESH_NODES="ip1 ip2 ip3"` — pre-configure satellite IPs

---

## Out of Scope

- **swconfig** — not needed; tagging is done by the Linux CPU stack before the
  hardware switch, which passes frames through transparently
- **eth0 / VLANs 501-503** — firmware-managed, never modified by these scripts
- **PPE/EDMA kernel rebuild** — not needed for basic operation; existing
  `skb_vlan_push` (confirmed at kernel offset 0x008dec83) handles software-path
  tagging. Revisit only if NSS offload is broken and throughput is unacceptable
- **hostapd config templates** — reference documentation only; ASUS generates
  the real files into `/tmp/etc/Wireless/conf/` at runtime and `restart_vlan`
  patches them in place
- **Web UI (ASP page)** — ASUS httpd on stock firmware does not serve custom
  pages from `/jffs/www/`. Use `vlan-config.sh` for all VLAN management
