# This is the configuration.nix for a Macbook Pro
# that I have converted to my personal server.
# To apply it, run `sudo nixos-rebuild switch`.

# This file (and hardware-configuration.nix) was originally generated
# by `nixos-generate-config` but I am customizing it 

# To sync and apply: nas-config/deploy-over-ssh.sh

# Edit this configuration file to define what should be installed on
# your system. Help is available in the configuration.nix(5) man page, on
# https://search.nixos.org/options and in the NixOS manual (`nixos-help`).

{ config, lib, pkgs, ... }:

let
  dvdbackup = pkgs.callPackage (pkgs.fetchFromGitHub {
    owner = "yonran";
    repo = "dvdbackup";
    rev = "b42f1efe10bea9a412de5a34b0a8ebe86db70fe3";
    sha256 = "sha256-fDAgFOGlL384a4s0GIzSFlkUSaGUUwzX+iJk3QsjBUg=";
  }) {};

  # 2025-11-16/2025-11-19/2025-11-23/2025-11-24/2025-11-25 logs show that when interface enp7s0u2u4 vanishes the TB chain is wedged in
  # runtime power-management: the root ports (0000:05:04.0/05:01.0) first report
  # "Unable to change power state from D3hot to D0, device inaccessible", then the USB NIC follows with
  # "r8152 ... NETDEV WATCHDOG ... Tx timeout"/"Stop submitting intr, status -108" and finally the XHCI dies.
  # Forcing only the child XHCI out of D3 (previous attempt) didn't help because the parent bridges had
  # already removed the entire hierarchy. This helper script now reproduces the manual rescue sequence:
  # toggle Thunderbolt authorization (as if we replugged the dock), forcibly remove the failing bridges
  # plus the XHCI function, and rescan PCI before giving up and rebooting.
  resetThunderboltXhci = pkgs.writeShellScript "reset-thunderbolt-xhci" ''
    #!${pkgs.bash}/bin/bash
    # NOTE: not set -e -- the recovery path must run to completion (and reach the
    # reboot fallback) even when individual rescue steps fail.
    set -uo pipefail

    # Stable anchor: the Thunderbolt upstream switch sits directly under PCH root
    # port 0000:00:1c.4, so its BDF never moves. Its downstream-port bridges (PCI
    # bus 05) and the xHCI below them are what drop off the PCIe bus when the
    # controller wedges. Removing+rescanning THIS node re-trains the link
    # (validated 2026-06-12: it re-enumerated the entire USB tree, no reboot).
    TB_UPSTREAM="0000:04:00.0"

    log() { printf '%s\n' "$1"; }

    # DETECTION -- device-agnostic, assumes nothing is plugged into the hub.
    # The wedge ("xhci_hcd ... assume dead") drops the PCIe link to the bus-05
    # bridges: their config space then reads back all-ones (ffff) even though the
    # sysfs nodes linger and still report power_state=D0/active (verified 2026-06-12).
    # So device-node presence, driver binding, and power_state are ALL useless as
    # signals -- only a config-space read distinguishes alive (8086) from wedged
    # (ffff). We anchor on the fixed TB_UPSTREAM and scan its children rather than
    # hardcoding the xHCI's own BDF, because a hot rescan can re-enumerate the xHCI
    # at a new address. (This replaces the old checks: the USB-NIC-disappeared
    # trigger went moot when the RTL8153 was deauthorized, and the "is the xHCI PCI
    # node present?" check never fired because the node lingers when the HC dies.)
    link_wedged() {
      local cfg v
      for cfg in /sys/bus/pci/devices/$TB_UPSTREAM/0000:*/config; do
        [ -r "$cfg" ] || continue
        v=$(od -An -tx2 -N2 "$cfg" 2>/dev/null | tr -d ' ')
        [ "$v" = "ffff" ] && return 0
      done
      return 1
    }

    # Backstop: a wedge that somehow slips past the link check still shows up as a
    # SUSPENDED ZFS pool (the DAS dropped, failmode=wait). procfs read -- instant,
    # and it never touches the dead device, so it cannot hang.
    suspended_pools() {
      local f
      for f in /proc/spl/kstat/zfs/*/state; do
        [ -r "$f" ] || continue
        [ "$(cat "$f")" = "SUSPENDED" ] && basename "$(dirname "$f")"
      done
    }

    # Device paths of every imported pool's data disks, from ZFS's own config. Cache
    # devices are excluded because the cache is the internal NVMe, which outlives the
    # dock. `was /dev/...` on an UNAVAIL member is matched too. zpool status only reads
    # kernel state, so this does not wake sleeping disks.
    pool_member_paths() {
      local p
      timeout 25 ${config.boot.zfs.package}/bin/zpool list -H -o name | while read -r p; do
        timeout 25 ${config.boot.zfs.package}/bin/zpool status -P "$p" \
          | sed '/^[[:space:]]*cache[[:space:]]*$/,$d' \
          | grep -oE '/dev/[^[:space:]]+'
      done
    }
    MEMBERS=()
    load_members() { mapfile -t MEMBERS < <(pool_member_paths); }
    members_present() {
      local m n=0
      for m in "''${MEMBERS[@]}"; do
        [ -b "$m" ] && n=$((n + 1))
      done
      echo "$n"
    }
    # A pool with no I/O stays ONLINE with its disks gone, and the link and suspended
    # checks both pass (observed 2026-11-06: 11:43-15:55 and 19:54-00:00 with no disks,
    # ending only when the next write suspended the pool). Require ALL members gone so
    # that one dead disk cannot trigger a bus reset that takes down the healthy ones.
    # Members come from imported pools, so a reboot with the enclosure off cannot loop:
    # no pool gets imported, so nothing is expected.
    all_members_gone() {
      load_members
      [ "''${#MEMBERS[@]}" -gt 0 ] && [ "$(members_present)" -eq 0 ]
    }

    if ! link_wedged && [ -z "$(suspended_pools)" ]; then
      all_members_gone || exit 0
      # Don't reset the bus over a brief USB re-enumeration.
      sleep 20
      all_members_gone || exit 0
      log "all ''${#MEMBERS[@]} pool member disks are gone, though the link is up and no pool is suspended"
    fi
    log "Thunderbolt USB stack wedged (suspended pools: $(suspended_pools | tr '\n' ' ')); attempting remove+rescan recovery"
    load_members

    # Re-train the dead PCIe link: drop the whole TB switch subtree, then rescan.
    reset_bus() {
      if [ -e "/sys/bus/pci/devices/$TB_UPSTREAM/remove" ]; then
        log "removing $TB_UPSTREAM"
        printf '1\n' > "/sys/bus/pci/devices/$TB_UPSTREAM/remove" || true
      fi
      sleep 2
      printf '1\n' > /sys/bus/pci/rescan
      log "PCI rescan triggered for Thunderbolt hierarchy"
    }
    # Disks attach up to ~22s after the rescan (observed 2026-06-12 and 2026-11-07).
    wait_for_members() {
      local i
      for i in $(seq 1 15); do
        [ "$(members_present)" -eq "''${#MEMBERS[@]}" ] && return 0
        sleep 3
      done
      return 1
    }

    # A rescan can bring the link back while the dock's USB controllers fail to probe
    # (`probe with driver xhci_hcd failed with error -16`), so no disks ever return
    # (observed 2026-11-06 at 11:43, 11:57 and 19:54). A later reset of the healthy link
    # did bring them back (15:55 and 00:00), so reset again if NO disks return. If only
    # some are back, don't reset: that would pull the ones that made it.
    reset_ok=""
    for round in 1 2 3; do
      reset_bus
      if wait_for_members; then
        reset_ok=1
        break
      fi
      present="$(members_present)"
      log "after reset $round of 3: $present of ''${#MEMBERS[@]} pool member disks are back"
      if [ "$present" -gt 0 ]; then
        reset_ok=1
        break
      fi
    done
    if [ -z "$reset_ok" ]; then
      log "recovery failed: no pool member disks after 3 resets; rebooting"
      ${pkgs.systemd}/bin/systemctl reboot
      exit 0
    fi

    # Wait for the re-enumerated DAS to fully re-attach as block devices and for its
    # /dev/disk/by-id symlinks to reappear, THEN tell ZFS to retry I/O. The SCSI/UAS
    # disk attach lags USB enumeration by ~20s (observed 2026-06-12: USB re-enumerated
    # at +1s after rescan but `sd [sdd] Attached SCSI disk` only +21s); a `zpool clear`
    # issued too early resumes the pool, immediately hits I/O on a not-yet-ready disk,
    # and re-suspends it. So `udevadm settle` first, then RETRY `zpool clear` until the
    # pool actually stays resumed (or we give up and reboot). The old script never ran
    # `zpool clear` at all, so it always fell through to a reboot.
    #
    # `timeout` wraps each clear because `zpool clear` can block in uninterruptible D
    # state when a pool is suspended mid-`zfs send|recv` (observed 2026-06-13: a clear
    # wedged for 40h, hanging this whole oneshot so it never reached the reboot below
    # and the timer could never re-run). NOTE: a true D-state process ignores the kill,
    # so `timeout` may not return either -- the real backstop is the service-level
    # TimeoutStartSec + OnFailure=reboot.target (see systemd.services below).
    ${pkgs.systemd}/bin/udevadm settle --timeout=30 || true
    for attempt in $(seq 1 12); do
      mapfile -t SUSPENDED < <(suspended_pools)
      [ "''${#SUSPENDED[@]}" -eq 0 ] && break
      for p in "''${SUSPENDED[@]}"; do
        log "clearing suspended pool $p (attempt $attempt)"
        # backuppool kept failing to clear 34s after its disk returned (2026-11-07),
        # ending in a reboot. Before giving up, also try reopening its devices. -n keeps
        # a running scrub from restarting.
        if [ "$attempt" -gt 3 ]; then
          timeout 25 ${config.boot.zfs.package}/bin/zpool reopen -n "$p" || true
        fi
        timeout 25 ${config.boot.zfs.package}/bin/zpool clear "$p" || true
      done
      sleep 5
    done

    # A pool that was not suspended during the reset never gets cleared, so it can keep
    # stale device handles until its next I/O fails (suspected cause of the 2026-11-06
    # 16:22 backuppool error, 27 minutes after the 15:55 reset). Reopen all pools.
    if [ -z "$(suspended_pools)" ]; then
      timeout 25 ${config.boot.zfs.package}/bin/zpool list -H -o name | while read -r p; do
        timeout 25 ${config.boot.zfs.package}/bin/zpool reopen -n "$p" \
          || log "zpool reopen failed for $p"
      done
    fi

    # A pool can resume on one mirror side before the other disk has re-attached.
    # ZFS then marks the late disk UNAVAIL and never retries, leaving the mirror
    # degraded indefinitely (observed 2026-11-06: last `zpool clear` at rescan +15s,
    # second disk attached at +22s, pool stayed DEGRADED until a manual `zpool
    # online`). So keep onlining missing leaf vdevs, by guid because by-id paths
    # are ambiguous during re-enumeration. Parent mirrors report DEGRADED, not these
    # states, so only leaves match.
    missing_members() {
      local p guid state rest
      timeout 25 ${config.boot.zfs.package}/bin/zpool list -H -o name | while read -r p; do
        timeout 25 ${config.boot.zfs.package}/bin/zpool status -g "$p" | while read -r guid state rest; do
          [[ "$guid" =~ ^[0-9]+$ ]] || continue
          case "$state" in
            UNAVAIL|REMOVED|FAULTED) printf '%s %s\n' "$p" "$guid" ;;
          esac
        done
      done
    }
    for attempt in $(seq 1 12); do
      [ -n "$(suspended_pools)" ] && break
      mapfile -t MISSING < <(missing_members)
      [ "''${#MISSING[@]}" -eq 0 ] && break
      for m in "''${MISSING[@]}"; do
        read -r p guid <<< "$m"
        log "onlining pool $p member $guid (attempt $attempt)"
        timeout 25 ${config.boot.zfs.package}/bin/zpool online "$p" "$guid" || true
      done
      sleep 5
    done

    if ! link_wedged && [ -z "$(suspended_pools)" ]; then
      # A still-missing disk is not worth a reboot: the pool is serving I/O, and the
      # ZfsPoolNotOnline alert stays firing until someone looks.
      # ZFS state alone isn't proof: it said ONLINE with no disks attached. Check the
      # devices too.
      still_missing="$(missing_members | tr '\n' ' ')"
      present="$(members_present)"
      if [ -n "$still_missing" ] || [ "$present" -ne "''${#MEMBERS[@]}" ]; then
        log "recovery incomplete: $present of ''${#MEMBERS[@]} member disks present; ZFS reports missing: ''${still_missing:-none}"
      else
        log "recovery succeeded: PCIe link back, pools resumed, all ''${#MEMBERS[@]} member disks present"
      fi
      exit 0
    fi

    log "recovery failed; rebooting to clear wedged Thunderbolt controller"
    ${pkgs.systemd}/bin/systemctl reboot
  '';

  # Recover the Broadcom BCM4350 WiFi (0000:02:00.0, brcmfmac) when it fails to probe at boot.
  #
  # WHY: WiFi (wlp2s0) is this headless box's ONLY remote path (the USB NIC is deauthorized). After a
  # *forced* reboot -- e.g. the xHCI watchdog / reboot.target 2-min cap killing services because a ZFS
  # pool is suspended (observed 2026-06-14) -- the card's PCIe interface re-enumerates normally (config
  # space + BARs + bridge window all identical to a good boot, no AER/link/power errors) but the chip
  # CORE behind the BAR is left unreset: every MMIO read returns 0xffffffff, so
  # `brcmf_chip_recognition` can't read the chip id, `brcmf_pcie_probe` aborts, and no wlp2s0 is
  # created -> the box is stranded off-network until someone is physically present. A graceful reboot
  # resets the chip and it comes up fine; the forced reboot doesn't.
  #
  # FIX: 02:00.0 reports `reset_method: bus`, so writing its `reset` does a secondary-bus reset
  # (PERST# on the link) -- a real chip reset that a plain rescan cannot do. Wait for the normal probe
  # first; only if wlp2s0 is still absent after ~30s do we bus-reset + remove + rescan to re-probe the
  # now-reset chip. The wlp2s0-absent guard means this can NEVER reset a working WiFi (so it's a no-op
  # on healthy boots and during a deploy). Best-effort: if all attempts fail the box is no worse off.
  restoreWifiScript = pkgs.writeShellScript "restore-wifi" ''
    #!${pkgs.bash}/bin/bash
    set -uo pipefail
    DEV="0000:02:00.0"
    log() { printf '%s\n' "$1"; }

    # Give the normal brcmfmac probe time to bring wlp2s0 up; exit untouched if it does.
    for i in $(seq 1 15); do
      [ -e /sys/class/net/wlp2s0 ] && exit 0
      sleep 2
    done

    log "wlp2s0 still absent ~30s after boot; attempting WiFi PCIe recovery on $DEV"
    for attempt in 1 2 3; do
      if [ -e "/sys/bus/pci/devices/$DEV/reset" ]; then
        log "secondary-bus reset of $DEV (attempt $attempt)"
        printf '1\n' > "/sys/bus/pci/devices/$DEV/reset" || true
        sleep 2
      fi
      if [ -e "/sys/bus/pci/devices/$DEV/remove" ]; then
        printf '1\n' > "/sys/bus/pci/devices/$DEV/remove" || true
        sleep 2
      fi
      printf '1\n' > /sys/bus/pci/rescan || true
      for i in $(seq 1 10); do
        if [ -e /sys/class/net/wlp2s0 ]; then
          log "wlp2s0 recovered after attempt $attempt"
          exit 0
        fi
        sleep 2
      done
    done

    log "WiFi recovery failed after 3 attempts; wlp2s0 still absent"
    exit 1
  '';

  hdparmSetScript = pkgs.writeShellScript "hdparm-set" ''
    DEVICE="$1"
    # Check if APM is supported, set it if so
    if ! ${pkgs.hdparm}/bin/hdparm -B "$DEVICE" 2>&1 | grep -q "not supported"; then
      ${pkgs.hdparm}/bin/hdparm -B 127 "$DEVICE"
    fi
    # Always set sleep timer.
    #
    # -S 24 = 2 minutes, and it MUST stay below the smartctl_exporter poll
    # interval (5m, see home-monitoring.nix). That ordering is load-bearing,
    # not a tuning preference. The exporter runs `smartctl -n standby`
    # (--smartctl.powermode-check=standby, its default), which only avoids
    # *waking* a drive that is already asleep; on an awake drive it still
    # issues SMART READ DATA, and that access resets the ATA standby
    # countdown. So with timer >= poll interval the countdown is reset before
    # it can ever expire and the drive never sleeps -- a deadlock, since the
    # poll is only gentle once the drive is already down.
    #
    # This was broken from 2026-06-21 (when the timer was raised to -S 120 =
    # 10 minutes, inverting the ordering) until 2026-08-02. Measured on the
    # idle sdc, which is in no pool and had ~zero I/O since boot:
    #   -S 120 (10m): still ACTIVE_OR_IDLE after 13 minutes
    #   -S 24  (2m):  STANDBY within 4 minutes
    #   -S 1   (5s):  STANDBY within 30 seconds
    ${pkgs.hdparm}/bin/hdparm -S 24 "$DEVICE"

    # SCT Error Recovery Control (a.k.a. TLER/ERC), 70 = 7.0 seconds.
    #
    # With ERC disabled a drive that hits a marginal sector retries internally
    # for up to ~2 minutes. The kernel's SCSI timeout is 30s (see
    # /sys/block/*/device/timeout), so the kernel gives up FIRST and resets the
    # bus. On this box every disk hangs off the TerraMaster USB DAS, and a bus
    # reset there is the first domino of the known xHCI-wedge cascade: DAS
    # disconnects -> ZFS pools suspend -> hung reboot (see the r8152/xhci notes
    # at the top of this file). Capping recovery at 7s makes the drive report
    # the error quickly instead, so ZFS just repairs the block from the mirror.
    #
    # Checked 2026-08-02: all five disks support the command, but only sda
    # (ST12000NM0538, a Seagate enterprise drive) shipped with it enabled at
    # 70/70. sdc/sdd/sde/sdf were all "Disabled".
    #
    # ERC is volatile -- it resets on power cycle -- which is exactly why this
    # lives in the udev-triggered per-device unit rather than being set once.
    DEV_NAME="$(${pkgs.coreutils}/bin/basename "$DEVICE")"
    if ${pkgs.smartmontools}/bin/smartctl -l scterc "$DEVICE" 2>&1 \
         | grep -q 'SCT Error Recovery Control'; then
      ${pkgs.smartmontools}/bin/smartctl -l scterc,70,70 "$DEVICE" >/dev/null 2>&1 || true
    fi
    # Verify rather than trust: some drives accept the command and ignore it.
    # If ERC is not actually active, do the opposite fix -- let the kernel wait
    # longer than the drive's worst-case recovery so it never resets the bus.
    if ! ${pkgs.smartmontools}/bin/smartctl -l scterc "$DEVICE" 2>&1 \
           | grep -qE 'Read: +70'; then
      echo 180 > "/sys/block/$DEV_NAME/device/timeout" || true
    fi
  '';

  # Disable the TX-segmentation offloads on the Realtek RTL8153 USB NIC (driver: r8152).
  #
  # WHY: The recurring whole-system wedge ("xhci_hcd 0000:07:00.0: xHCI host controller not
  # responding, assume dead" -> all USB devices incl. the TerraMaster DAS disconnect -> ZFS pools
  # suspend -> 30-min hung reboot) is *triggered by this NIC*, not the disks or a power brownout.
  # Diagnosed 2026-06-04 from journald: every crash boot (-1..-5) logged an r8152 distress event
  # (NETDEV WATCHDOG / "Tx timeout" / "Stop submitting intr, status -108"); the one healthy boot
  # logged none. Boot -3 caught the ordering directly:
  #     r8152 enp7s0u2u4: NETDEV WATCHDOG: transmit queue 0 timed out 5184 ms
  #     r8152 enp7s0u2u4: Tx timeout
  #     xhci_hcd 0000:07:00.0: xHCI host controller not responding, assume dead
  # Ruled out: no AER/PCIe errors (not signal integrity), no overcurrent/VBUS (not brownout, and the
  # DAS is self-powered), random uptimes 2h41m..16h11m and times-of-day 07:38..20:57 (not a cron),
  # disks idle with no precursor I/O (not storage). See crashes.md (2026-06-04) for the full writeup.
  #
  # MECHANISM (confirmed in the kernel source, drivers/net/usb/r8152.c @ v6.12):
  #   - features/hw_features advertise NETIF_F_TSO | NETIF_F_TSO6 | NETIF_F_SG, on by default
  #     (r8152.c:9857-9867). RTL8153 is RTL_VER_03+, so none of these are gated off for our chip.
  #   - HW TSO is fragile: a transport-offset limit (GTTCPHO_MAX=127) and a 16 KB tx-aggregation
  #     buffer force software-segmentation workarounds (r8152_csum_workaround r8152.c:2210-2249,
  #     rtl8152_features_check r8152.c:2916-2930).
  #   - On a stuck TX queue the 5 s watchdog (RTL8152_TX_TIMEOUT = 5*HZ, r8152.c:761) fires
  #     rtl8152_tx_timeout(), which calls usb_queue_reset_device() (r8152.c:2848-2855) -- that USB
  #     reset is what wedges the shared Alpine Ridge xHCI and takes the disks down with it.
  # Disabling tso/tso6 means the chip's segmentation engine is never exercised, so that path can't
  # stall. gso is the software companion that would otherwise still hand large segments to the driver.
  #
  # EVIDENCE: mixed. Realtek's own engineer (Hayes Wang) root-caused one r8152 TX-timeout to TSO and
  # a missing ndo_features_check, with `ethtool -K tso off` as the workaround
  #   https://groups.google.com/a/chromium.org/g/chromium-os-dev/c/xA2T6WyegQ4
  # but other r8152 "Tx timeout / HC died" cases were firmware/kernel regressions (OpenWrt #22130
  # https://github.com/openwrt/openwrt/issues/22130 ; Pop!_OS #3600
  # https://github.com/pop-os/pop/issues/3600 ; Arch BBS #213517
  # https://bbs.archlinux.org/viewtopic.php?id=213517 ) and one user found offload tuning did NOT
  # help (RPi #5239 https://github.com/raspberrypi/linux/issues/5239 ).
  #
  # VALIDATION RESULT (2026-06-04): FAILED for us. With the minimal tso/tso6/gso set disabled for
  # ~2h the box crashed again identically (r8152 Tx timeout -> xHCI assume dead at 14:16). So the
  # segmentation engine is NOT the (sole) trigger. Below we escalate to the maximal set (adds sg/tx,
  # which also force the segmentation features off) as a last cheap shot -- low odds. The real fix is
  # to move networking off USB onto a Thunderbolt PCIe NIC (Aquantia AQC107, atlantic) via a
  # Thunderbolt PD dock; see crashes.md / Readme.md. (The 2-min reboot.target cap DID work that
  # crash: down ~5min instead of ~30.) Leave this service in place -- harmless, and it's the live
  # test of the escalated set.
  #
  # Offloads disabled (ethtool name -> kernel flag): tso -> NETIF_F_TSO, tx-tcp6-segmentation ->
  # NETIF_F_TSO6, gso -> generic (software) segmentation, sg -> NETIF_F_SG (the TSO enabler),
  # tx -> TX checksum (its removal forces sg/tso off too). RX-path (rx/gro/lro) is left enabled --
  # not on the transmit-queue-timeout path.
  r8152DisableTxOffloadScript = pkgs.writeShellScript "r8152-disable-tx-offload" ''
    IFACE="$1"
    ${pkgs.ethtool}/bin/ethtool -K "$IFACE" tso off tx-tcp6-segmentation off gso off sg off tx off
  '';

  # Dyson integration for Home Assistant
  # nixpkgs 26.05: home-assistant.python.pkgs -> home-assistant.python3Packages
  libdyson-neon = pkgs.home-assistant.python3Packages.callPackage ./libdyson-neon.nix { };
  dyson-ha = pkgs.callPackage ./dyson-ha.nix {
    buildHomeAssistantComponent = pkgs.buildHomeAssistantComponent;
    inherit libdyson-neon;
  };
in
{
  imports =
    [ # Include the results of the hardware scan.
      ./hardware-configuration.nix
      ./zfs-backup-module.nix
      ./home-monitoring.nix
      ./modules/email.nix
      ./owntracks-recorder-service.nix
      ./modules/immich.nix
      ./modules/monitoring-scripts.nix
      ./modules/zfs-unlock-web.nix
      ./modules/forgejo.nix
      ./modules/pocket-id.nix
      ./modules/rustdesk-api.nix
    ];
  # Socket buffer tuning for TCP over high-latency links
  #
  # Bandwidth-delay product: 52ms RTT × 5.35 MB/s upload = 278 KB minimum buffer.
  # Before tuning (131KB default): 400 KB/s. After (512KB+): 5 MB/s.
  # Test: ssh home.yonathan.org "dd if=/dev/zero bs=1M count=100" | dd of=/dev/null bs=1M
  #
  # Also set to 8MB for QUIC (quic-go wants 7MB per
  # https://github.com/quic-go/quic-go/wiki/UDP-Buffer-Sizes).
  # If too small, Caddy logs (see journalctl -u caddy):
  # “failed to increase receive buffer size (wanted: 7168 kiB, got XXX kiB)”
  boot.kernel.sysctl = {
    "net.core.rmem_max" = 8388608;         # 8MB max for all sockets (inc. TCP and UDP/QUIC)
    "net.core.wmem_max" = 8388608;         # 8MB max for all sockets
    "net.core.rmem_default" = 1048576;     # 1MB default for UDP (TCP uses tcp_rmem)
    "net.core.wmem_default" = 1048576;     # 1MB default for UDP (TCP uses tcp_wmem)
    "net.ipv4.tcp_rmem" = "4096 131072 8388608";  # TCP-specific: min default max
    "net.ipv4.tcp_wmem" = "4096 131072 8388608";  # TCP-specific: min default max
  };

  # enable zfs-backup-module
  services.zfsBackup = {
    enable = true;
    source_pool = "firstpool";
    source_fs = "family";
    backup_pool = "backuppool";
    backup_fs = "family_backup";
  };
  # enable home-monitoring
  services.home-monitoring = {
    enable = true;
  };
  # email relay MTA (local Postfix only; used by Alertmanager/ZED)
  services.alertingEmail = {
    enable = true;
    hostname = "home.yonathan.org";
    relay = {
      enable = true;
      host = "smtp.gmail.com";
      port = 587;
      username = "yonathan@gmail.com";
      envelopeFrom = "yonathan@gmail.com";
    };
  };

  # alert email settings for monitoring
  services.home-monitoring.alertEmail = {
    toAddress = "yonathan@gmail.com";
    fromAddress = "yonathan@gmail.com";
    smtpSmarthost = "127.0.0.1:25"; # local Postfix
  };
  # enable mqtt server (needed for owntracks-recorder)
  services.mosquitto = {
    enable = true;
    listeners = [
      {
        port = 1883;
        address = "localhost";  # This enables both ::1 and 127.0.0.1
        settings = {
          allow_anonymous = true;
        };
      }
      {
        port = 1883;
        address = "192.168.29.3"; # wireguard
        settings = {
          allow_anonymous = true;
        };
      }
    ];
  };


  boot.supportedFilesystems = [ "zfs" ];
  # ZFS is not needed during early boot and this flag is recommended to be off
  # (https://openzfs.github.io/openzfs-docs/Getting%20Started/NixOS/)
  boot.zfs.forceImportRoot = false;
  # Import ZFS pools at boot (encrypted datasets stay locked until unlocked via web UI)
  boot.zfs.extraPools = [ "firstpool" "backuppool" ];
  # Don't prompt for encryption keys at boot - use web UI instead
  boot.zfs.requestEncryptionCredentials = false;

  # Scheduled scrubs. Until 2026-08-02 there were none -- scrubs were run by
  # hand, and the record showed why that doesn't hold: firstpool last completed
  # 2026-06-21, and backuppool's was *canceled* on 2026-06-18 and never rerun.
  # A scrub is what turns silent bit-rot into a repair while the mirror still
  # has a good copy, so it needs to be automatic.
  #
  # Monthly, not the module's weekly default: firstpool's last full scrub took
  # 2 days 15 hours, so weekly would leave the pool scrubbing ~40% of the time.
  #
  # Only firstpool here. backuppool is deliberately scrubbed on a different
  # week (see the timer below) rather than adding it to `pools`: every disk in
  # this box shares one USB DAS, so scrubbing both pools at once would put
  # three drives' worth of sustained reads through a single link that already
  # has a history of wedging under load.
  services.zfs.autoScrub = {
    enable = true;
    pools = [ "firstpool" ];
    # First Sunday of the month, 03:00.
    interval = "Sun *-*-1..7 03:00:00";
    randomizedDelaySec = "30min";
  };

  # backuppool's scrub, offset two weeks from firstpool's so the two never
  # overlap on the shared USB bus. Single-disk pool (~3.8T), so this is a much
  # shorter run than firstpool's.
  systemd.services.zfs-scrub-backuppool = {
    description = "ZFS scrub of backuppool";
    after = [ "zfs-import.target" ];
    serviceConfig = {
      Type = "oneshot";
      # -w waits for completion so the unit's runtime reflects the real scrub
      # and a failure is visible in `systemctl status` rather than fire-and-forget.
      #
      # The in-progress guard mirrors what the upstream autoScrub module does:
      # ZFS resumes an interrupted scrub automatically on import, so after a
      # crash+reboot a scrub can already be running when the timer fires, and a
      # plain `zpool scrub` would then fail with "currently scrubbing". Wait for
      # the running one instead of erroring.
      ExecStart = pkgs.writeShellScript "zfs-scrub-backuppool" ''
        if ${config.boot.zfs.package}/bin/zpool status backuppool | grep -q "scrub in progress"; then
          exec ${config.boot.zfs.package}/bin/zpool wait -t scrub backuppool
        else
          exec ${config.boot.zfs.package}/bin/zpool scrub -w backuppool
        fi
      '';
    };
  };
  systemd.timers.zfs-scrub-backuppool = {
    description = "Monthly scrub of backuppool (offset from firstpool's)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Third Sunday of the month, 03:00.
      OnCalendar = "Sun *-*-15..21 03:00:00";
      Persistent = true;
      RandomizedDelaySec = "30min";
    };
  };

  # Load software watchdog module (softdog) for system hang protection
  # Intel TCO hardware watchdog isn't available on this MacBook Pro hardware,
  # so we use softdog which provides kernel-level watchdog functionality
  boot.kernelModules = [ "softdog" ];
  # hostId is written to /etc/hostid.
  # It should be unique among your computers so that zfs import gives an error
  # when you zfs import a zpool to another computer without exporting it first.
  networking.hostId = "2220fa03";
  networking.firewall = {
    # enable wireguard https://nixos.wiki/wiki/WireGuard
    # also open UDP/443 for HTTP/3 (QUIC)
    allowedUDPPorts = [ 51820 443 ];
    # enable iperf
    allowedTCPPorts = [ 5201 80 443 ];
    # Tailscale: strict rp_filter drops its return packets
    checkReversePath = "loose";
  };
  networking.firewall.interfaces.wg0 = {
    allowedTCPPorts = [
      1883 # mosquitto mqtt
      8083 # owntracks-recorder ot-recorder
      8123 # home-assistant
    ];
  };

  # enable wireguard https://nixos.wiki/wiki/WireGuard
  networking.wireguard.interfaces = {
    # "wg0" is the network interface name. You can name the interface arbitrarily.
    wg0 = {
      # Determines the IP address and subnet of the server's end of the tunnel interface.
      ips = [ "192.168.29.3/24" ];

      # The port that WireGuard listens to. Must be accessible by the client.
      listenPort = 51820;

      # Set MTU to 1280 to avoid PMTU blackhole issues. Path MTU testing shows
      # 1368 bytes max (AT&T SF to Comcast Seattle), but 1280 provides safe margin
      # for WireGuard overhead and is the IPv6 minimum MTU (RFC 8200).
      mtu = 1280;

      # This allows the wireguard server to route your traffic to the internet and hence be like a VPN
      # For this to work you have to set the dnsserver IP of your router (or dnsserver of choice) in your clients
      # postSetup = ''
      #   ${pkgs.iptables}/bin/iptables -t nat -A POSTROUTING -s 10.100.0.0/24 -o eth0 -j MASQUERADE
      # '';

      # This undoes the above command
      # postShutdown = ''
      #   ${pkgs.iptables}/bin/iptables -t nat -D POSTROUTING -s 10.100.0.0/24 -o eth0 -j MASQUERADE
      # '';

      # Path to the private key file.
      #
      # Note: The private key can also be included inline via the privateKey option,
      # but this makes the private key world-readable; thus, using privateKeyFile is
      # recommended.
      privateKeyFile = "/private/wireguard_key";
      generatePrivateKeyFile = true;

      peers = [
        # List of allowed peers.
        {
          # 2023 work laptop WireGuard.app
          publicKey = "8fv8YGguu/6DUAD/FHNDZJYF1UfphJAJGfbreDS8S0I=";
          # List of IPs assigned to this peer within the tunnel subnet. Used to configure routing.
          allowedIPs = [ "192.168.29.4/32" ];
        }
        { # pixel 6 android
          publicKey = "4boY8Zz2DokrHk85BhuUhfIgFIeanUp8HCY9hlyG6nw=";
          # List of IPs assigned to this peer within the tunnel subnet. Used to configure routing.
          allowedIPs = [ "192.168.29.5/32" ];
        }
        { # N iPhone
          publicKey = "O703HWP3+ZYx4Imhv4Nfbqg6Y8DJ8/JNOISmMPYDMDo=";
          # List of IPs assigned to this peer within the tunnel subnet. Used to configure routing.
          allowedIPs = [ "192.168.29.6/32" ];
        }
        { # N laptop
          publicKey = "jW3RCtvVvbYYvKVAoWIATPKURTL5DnUCMpyLo+Lar2s=";
          # List of IPs assigned to this peer within the tunnel subnet. Used to configure routing.
          allowedIPs = [ "192.168.29.7/32" ];
        }
        { # M1 MacBook Pro (personal 2026)
          publicKey = "oKkCmiovv/MrsNi0SoL/t3sW84driWYIsak9/KO/Vic=";
          allowedIPs = [ "192.168.29.8/32" ];
        }
      ];
    };
  };

  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # This WD Caviar Green (WD10EADS) drive doesn't properly support the ATA STANDBY TIMER command (hdparm -S),
  # even though manual standby (hdparm -y) works immediately
  # and even though other drives in the same TDAS TerraMaster USB enclosure support hdparm -S.
  # So do not mount it by default.
  # fsType is required as of nixpkgs 26.05 (ZFS detection reads every fileSystem's fsType).
  fileSystems."/stuff" = { device = "/dev/disk/by-uuid/508E-0B16"; fsType = "exfat"; options = ["noatime" "nofail" "noauto"]; };
  fileSystems."/Primary" = { device = "/dev/disk/by-uuid/0AB088281A56593B"; fsType = "ntfs"; options = ["noatime" "nofail"]; };

  networking.hostName = "yonnas"; # Define your hostname. 
 
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [
    # `nixos-generate-config` discovered config.boot.kernelPackages.broadcom_sta,
    # but it is not free so `nix-rebuild` fails until we add this allowUnfree.
    "broadcom-sta"
  ];
  # Pick only one of the below networking options.
  # networking.wireless.enable = true;  # Enables wireless support via wpa_supplicant.
  networking.networkmanager.enable = true;  # Easiest to use and most distros use this by default.

  # Set your time zone.
  time.timeZone = "America/Los_Angeles";

  # Configure network proxy if necessary
  # networking.proxy.default = "http://user:password@proxy:port/";
  # networking.proxy.noProxy = "127.0.0.1,localhost,internal.domain";

  # Select internationalisation properties.
  # i18n.defaultLocale = "en_US.UTF-8";
  # console = {
  #   font = "Lat2-Terminus16";
  #   keyMap = "us";
  #   useXkbConfig = true; # use xkb.options in tty.
  # };

  # Enable the X11 windowing system.
  # services.xserver.enable = true;


  

  # Configure keymap in X11
  # services.xserver.xkb.layout = "us";
  # services.xserver.xkb.options = "eurosign:e,caps:escape";

  services.avahi.enable = true;
  services.avahi.publish = {
    enable = true;
    addresses = true; # publish the IP address of this machine
    workstation = true; # publish the machine as a workstatino, which includes the hostname
  };

  # enable samba and samba-wsdd https://nixos.wiki/wiki/Samba
  services.samba = {
    enable = true;
    openFirewall = true;
    settings = {
      global = {
        "workgroup" = "WORKGROUP";
        "server string" = "smbnix";
        "netbios name" = "smbnix";
        "security" = "user";
        #"use sendfile" = "yes";
        #"max protocol" = "smb2";
        # note: localhost is the ipv6 localhost ::1
        # 100.64.0.0/255.192.0.0 is the Tailscale CGNAT range (100.64.0.0/10)
        "hosts allow" = "192.168.1. 127.0.0.1 localhost 192.168.29. 100.64.0.0/255.192.0.0";
        "hosts deny" = "0.0.0.0/0";
        "guest account" = "nobody";
        "map to guest" = "bad user";
        # macOS interop: store Finder metadata/resource forks in xattrs
        # (via streams_xattr) instead of ._* AppleDouble sidecar files
        "fruit:metadata" = "stream";
        "fruit:resource" = "stream";
      };
      "public" = {
        "path" = "/firstpool/family/media";
        "browseable" = "yes";
        "read only" = "no";
        "guest ok" = "yes";
        "create mask" = "0644";
        "directory mask" = "0755";
        "force user" = "yonran";
        "force group" = "users";
        # Recycle bin for safe deletes
        "vfs objects" = "fruit streams_xattr recycle";
        "recycle:repository" = ".recycle";
        "recycle:keeptree" = "yes";
        "recycle:versions" = "yes";
        "recycle:touch" = "yes";
        "recycle:touch_mtime" = "yes";
        "recycle:exclude" = "*.tmp,*.temp,~$*";
        "recycle:exclude_dir" = ".recycle";
      };
      # Additional user shares within /firstpool/family
      "yonran" = {
        "path" = "/firstpool/family/yonran";
        "browseable" = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "create mask" = "0755";
        "directory mask" = "0755";
        "force user" = "yonran";
        "force group" = "users";
        "valid users" = "yonran";
        # Recycle bin for safe deletes
        "vfs objects" = "fruit streams_xattr recycle";
        "recycle:repository" = ".recycle";
        "recycle:keeptree" = "yes";
        "recycle:versions" = "yes";
        "recycle:touch" = "yes";
        "recycle:touch_mtime" = "no";
        "recycle:exclude" = "*.tmp,*.temp,~$*";
        "recycle:exclude_dir" = ".recycle";
      };
      # Curated photo tree; Immich indexes it read-only as /external (see modules/immich.nix).
      # gphotos-sync (google-photos-tools) writes Google Photos originals + XMP sidecars
      # into photos/google over this share.
      "photos" = {
        "path" = "/firstpool/family/photos";
        "browseable" = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "create mask" = "0755";
        "directory mask" = "0755";
        "force user" = "yonran";
        "force group" = "users";
        "valid users" = "yonran";
        # Recycle bin for safe deletes
        "vfs objects" = "fruit streams_xattr recycle";
        "recycle:repository" = ".recycle";
        "recycle:keeptree" = "yes";
        "recycle:versions" = "yes";
        "recycle:touch" = "yes";
        "recycle:touch_mtime" = "no";
        "recycle:exclude" = "*.tmp,*.temp,~$*";
        "recycle:exclude_dir" = ".recycle";
      };
      "nosiri" = {
        "path" = "/firstpool/family/nosiri";
        "browseable" = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "create mask" = "0755";
        "directory mask" = "0755";
        "force group" = "users";
        "valid users" = "nosiri";
        # Recycle bin for safe deletes
        "vfs objects" = "fruit streams_xattr recycle";
        "recycle:repository" = ".recycle";
        "recycle:keeptree" = "yes";
        "recycle:versions" = "yes";
        "recycle:touch" = "yes";
        "recycle:touch_mtime" = "no";
        "recycle:exclude" = "*.tmp,*.temp,~$*";
        "recycle:exclude_dir" = ".recycle";
      };
      "yonran+nosiri" = {
        "path" = "/firstpool/family/yonran+nosiri";
        "browseable" = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "create mask" = "0755";
        "directory mask" = "0755";
        "force user" = "yonran";
        "force group" = "users";
        "valid users" = "yonran nosiri";
        # Recycle bin for safe deletes
        "vfs objects" = "fruit streams_xattr recycle";
        "recycle:repository" = ".recycle";
        "recycle:keeptree" = "yes";
        "recycle:versions" = "yes";
        "recycle:touch" = "yes";
        "recycle:touch_mtime" = "no";
        "recycle:exclude" = "*.tmp,*.temp,~$*";
        "recycle:exclude_dir" = ".recycle";
      };
    };
  };
  services.samba-wsdd = {
    enable = true;
    openFirewall = true;
  };

  # Tailscale for remote access to SMB (and everything else) without port
  # forwarding. One-time login after deploy: sudo tailscale up
  services.tailscale = {
    enable = true;
    openFirewall = true; # UDP 41641 for direct (non-DERP) connections
  };

  # Hardware watchdog configuration to auto-reboot on kernel hangs/freezes
  # Uses Intel TCO (Timer/Watchdog) hardware watchdog (iTCO_wdt module)
  # This will catch ZFS hangs, kernel panics, and complete system freezes
  # that the USB NIC watchdog (reset-thunderbolt-xhci) cannot detect
  systemd.watchdog = {
    runtimeTime = "30s";   # Ping watchdog every 30 seconds during normal operation
    rebootTime = "2min";   # Wait 2 minutes before forcing reboot if system doesn't respond
  };

  # Shorten reboot.target's job timeout from the 30-min systemd default to 2 min.
  #
  # WHY: when a USB/xHCI wedge suspends the ZFS pools (failmode=wait), a reboot blocks on the
  # un-syncable pool -- the kernel threads txg_sync/zfs/umount sit in uninterruptible D-state and
  # CANNOT be SIGKILLed, so no per-service TimeoutStopSec can clear them. systemd already force-
  # reboots out of this via reboot.target's built-in JobTimeoutAction=reboot-force, but the default
  # JobTimeoutSec/JobRunningTimeoutSec is 30min, so the box stays hung ~30 min each time (observed
  # 2026-01-21 20:23->20:53 and 2026-06-04 04:42->05:12; see crashes.md). This only shortens that
  # backstop timer -- the action is unchanged. It applies to *every* reboot but has no effect on a
  # healthy one: those finish in seconds (units are individually killed at DefaultTimeoutStopSec=90s),
  # well under 2 min. Only a reboot that genuinely can't complete in 2 min (i.e. a wedge) is force-
  # rebooted -- the same safe power-cycle, at 2 min instead of 30. The forced cut is consistent: root
  # /nix /boot are journaled ext4/vfat on the internal NVMe (recover on next boot), and ZFS is
  # transactional, so it equals a power outage the pools already survive. asDropin extends the
  # upstream unit rather than replacing it (keeps Requires=, JobTimeoutAction=reboot-force, etc.).
  systemd.units."reboot.target" = {
    overrideStrategy = "asDropin";
    text = ''
      [Unit]
      JobTimeoutSec=120
      JobRunningTimeoutSec=120
    '';
  };

  # Allow Caddy to connect to the zfs-unlock-web Unix socket
  users.users.caddy.extraGroups = [ "zfs-unlock" ];
  # Grant Home Assistant access to the SkyConnect Zigbee dongle (/dev/ttyUSB0)
  users.users.hass.extraGroups = [ "dialout" ];

  # Home Assistant - home automation platform
  # - Listens on 8123 (HTTP)
  # - Config stored in /var/lib/hass for persistence
  # - Access via Caddy reverse proxy at homeassistant.yonathan.org
  # - HACS (Home Assistant Community Store) auto-installed for custom integrations
  services.home-assistant = {
    enable = true;
    # Configure to work with Caddy reverse proxy
    config = {
      default_config = {};
      http = {
        use_x_forwarded_for = true;
        trusted_proxies = [ "127.0.0.1" "::1" ];
        # Allow access from reverse proxy
        server_host = "127.0.0.1";
      };
    };
    extraComponents = [
      "met"          # Weather
      "mobile_app"   # Mobile app support
      "zeroconf"     # Auto-discovery
      "sun"          # Sun position
      "zha"          # Zigbee via SkyConnect (/dev/serial/by-id/usb-Nabu_Casa_SkyConnect_v1.0_*)
    ];
    # Custom components
    customComponents = [
      dyson-ha
    ];
  };

  # Enable CUPS to print documents.
  # services.printing.enable = true;

  # Caddy reverse proxy for Immich over HTTPS with rate limiting plugin and HSTS
  services.caddy = {
    enable = true;
    email = "yonathan@gmail.com"; # ACME contact
    # Build Caddy with plugins
    # NOTE: the hash below is a vendor hash over the exact plugin versions and the
    # nixpkgs `caddy.withPlugins` template (currently caddy 2.11.7 on NixOS 26.05),
    # so it must be regenerated whenever the plugin versions OR NixOS/nixpkgs change.
    # To regenerate:
    #   1. Set hash to "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    #   2. Run: sudo nixos-rebuild build 2>&1 | grep -A3 'hash mismatch'
    #   3. Update hash with the value shown in "got:"
    package = pkgs.caddy.withPlugins {
      plugins = [
        "github.com/mholt/caddy-ratelimit@v0.1.1-0.20250915152450-04ea34edc0c4"
        "github.com/caddy-dns/cloudflare@v0.2.3-0.20251204174556-6dc1fbb7e925"
        # v1.1.57+ resolves caddy-security placeholders ({file.}, {env.}) during
        # Provision() instead of Caddyfile parse time, which fixes #424 (env-var
        # placeholders) and #425 (secrets being baked into / exposed by the admin
        # /config/ API). See https://github.com/greenpau/caddy-security/pull/484
        "github.com/greenpau/caddy-security@v1.1.62"
      ];
      hash = "sha256-11eBE4OCVwFgKfTheGiG4ZxCO9rLQPeLaW1G/psy/e4=";
    };
    # Global Caddyfile (must be first). Use globalConfig to emit it at top.
    globalConfig = ''
      debug
      # Disable HTTP/3 (QUIC) due to poor performance on high-latency links.
      # quic-go's loss detection (RFC 9002) interprets packet reordering as loss,
      # causing congestion control to back off and limiting throughput to ~35% of TCP.
      # See: https://github.com/quic-go/quic-go/issues/5325
      # With http2, we get 5MB/s downloading from Comcast Seattle to Comcast SF.
      # With http3, we only get 1MB/s (even with wmem_max)
      servers {
        protocols h1 h2
      }
      # Ensure plugin directives order well
      order authenticate before respond
      order authorize before reverse_proxy

      # Configure caddy-security app: OIDC portal and policy. Two IdPs are
      # enabled during the Google->Pocket ID migration; Google is retired
      # once Pocket ID login is confirmed.
      security {
        # Define Google OAuth2 IdP using shortcut (client_id client_secret).
        # {$VAR} is expanded at Caddyfile-adapt time to the credential file path;
        # caddy-security resolves the outer {file.} during Provision() (v1.1.57+).
        oauth identity provider google {file.{$GOOGLE_CLIENT_ID_FILE}} {file.{$GOOGLE_CLIENT_SECRET_FILE}}

        # Self-hosted Pocket ID (generic OIDC driver). Endpoints/jwks are
        # auto-discovered from metadata_url. Pocket ID is proxied by THIS same
        # caddy, so a synchronous discovery fetch during Provision() would
        # dead-lock caddy startup (caddy asking caddy before it listens; see
        # greenpau/caddy-security#282). delay_start defers the fetch until
        # after caddy is up, and retry_* re-tries until Pocket ID answers.
        # client id (not secret) + secret come from credential files, same
        # {file.{$VAR}} pattern as google. Callback slug uses the provider
        # name: /auth/oauth2/pocketid/authorization-code-callback (registered
        # on the Pocket ID client for prometheus + unlock hosts).
        oauth identity provider pocketid {
          realm pocketid
          driver generic
          client_id {file.{$POCKETID_CLIENT_ID_FILE}}
          client_secret {file.{$POCKETID_CLIENT_SECRET_FILE}}
          scopes openid email profile
          base_auth_url https://id.yonathan.org/
          metadata_url https://id.yonathan.org/.well-known/openid-configuration
          delay_start 5
          retry_attempts 3
          retry_interval 5
        }

        # Authentication portal issues/validates tokens; requires a signing key
          authentication portal myportal {
            # Provide a signing key from file
            crypto key sign-verify {file.{$AUTH_SIGN_KEY_FILE}}
            enable identity provider google
            enable identity provider pocketid
            # Home-dashboard tiles shown on /auth/portal after login. Icons are
            # Line Awesome (las la-*) classes bundled with caddy-security (no
            # external fetch). This is just a launcher: prometheus + unlock use
            # this portal's session; the rest do their own Pocket ID auth.
            ui {
              links {
                "Prometheus"     https://prometheus.yonathan.org/    icon "las la-fire"
                "ZFS Unlock"     https://unlock.yonathan.org/        icon "las la-unlock-alt"
                "Grafana"        https://grafana.yonathan.org/       icon "las la-chart-line"
                "Immich"         https://photos.yonathan.org/        icon "las la-images"
                "Forgejo"        https://git.yonathan.org/           icon "las la-code-branch"
                "Home Assistant" https://homeassistant.yonathan.org/ icon "las la-home"
              }
            }
          }

        # Authorization policy: verify same key and set login URL
          authorization policy mypolicy {
            set auth url /auth/
            set redirect query parameter redirect_url
            crypto key verify {file.{$AUTH_SIGN_KEY_FILE}}
            allow email yonathan@gmail.com nosiri@gmail.com
          }
      }
    '';
    # https://caddyserver.com/docs/caddyfile/patterns#wildcard-certificates
    # To verify the converted json (with {$ENV} expanded), run curl localhost:2019/config/
    virtualHosts."*.yonathan.org".extraConfig = ''
      # Obtain a wildcard certificate for *.yonathan.org using DNS-01
      tls {
        # caddy has 2 types of interpolation that differ in when they are evaluated
        # apparently {file.{env.CLOUDFLARE_API_TOKEN_FILE}} does not work
        dns cloudflare {file.{$CLOUDFLARE_API_TOKEN_FILE}}
      }
      encode zstd gzip
      header {
        # Strict Transport Security (enable preload only if all subdomains are HTTPS)
        Strict-Transport-Security "max-age=31536000; includeSubDomains; preload"
      }

      # Public static file server for /firstpool/family/public_html.
      # No auth — deliberately world-readable. NOTE: Caddy's file_server
      # follows symlinks with no opt-out, and blocks only path-based ../
      # traversal; a symlink inside public_html pointing outside it will be
      # served. Do not place symlinks to secrets under this root.
      #
      # Directory listings (browse) are gated by depth: any subdirectory is
      # browsable, but the bare root / is NOT enumerable — a visitor must
      # know at least the first path segment. Files are still served at any
      # depth if the exact URL is known.
      @home host home.yonathan.org
      handle @home {
        root * /firstpool/family/public_html
        # 1+ segments ending in a slash => a subdirectory request (root / excluded)
        @browsable path_regexp ^(/[^/]+)+/$
        handle @browsable {
          file_server browse
        }
        # Everything else: serve files, but no directory listing (404 on bare dirs)
        handle {
          file_server
        }
      }

      @photos host photos.yonathan.org
      handle @photos {
        # Rate limit only auth endpoints, then proxy everything
        rate_limit {
          zone auth_zone {
            key {remote_host}
            events 3
            window 60s

            # POST on specific auth endpoints
            match {
              method POST
              path /api/auth/login /api/auth/admin-sign-up /api/auth/change-password /api/auth/session/unlock
            }

            # Any method on these endpoints
            match { path /api/auth/pin-code }
            match { path /api/shared-links/me }
          }
        }

        # See immich-proxy.socket in modules/immich.nix -- lazily starts the
        # immich-server and machine-learning containers on connection, stops
        # them after 10min idle.
        reverse_proxy unix//run/immich-proxy.sock
      }

      # Grafana (see grafana-proxy.socket in home-monitoring.nix -- lazily
      # starts Grafana on connection, stops it after 10min idle)
      @grafana host grafana.yonathan.org
      handle @grafana {
        reverse_proxy unix//run/grafana-proxy.sock
      }

      # Forgejo Actions runner API, routed straight to Forgejo's own socket,
      # bypassing forgejo-proxy. This is what makes Forgejo's idle shutdown
      # possible: the runner long-polls FetchTask over a permanently open
      # connection, so if this went through the proxy its connection count
      # would never reach zero and --exit-idle-time would never fire. The
      # runner is bound to forgejo.service (see modules/forgejo.nix), so it
      # only ever talks to this while Forgejo is already up; when Forgejo is
      # asleep the socket is absent and this 502s, but nothing is calling it.
      # Covers both the runner RPC (/api/actions) and artifact upload/download
      # (/api/actions_pipeline) -- both mounted under this prefix by Forgejo.
      # Must precede @git below: `handle` blocks are mutually exclusive and
      # match in source order, so the more specific matcher has to come first.
      @gitrunner {
        host git.yonathan.org
        path /api/actions*
      }
      handle @gitrunner {
        reverse_proxy unix//run/forgejo/forgejo.sock
      }

      # Forgejo git forge (see modules/forgejo.nix -- forgejo-proxy.socket
      # lazily starts Forgejo on connection, stops it after 10min idle)
      @git host git.yonathan.org
      handle @git {
        # Rate limit login attempts
        rate_limit {
          zone auth_zone {
            key {remote_host}
            events 5
            window 60s

            match {
              method POST
              path /user/login
            }
          }
        }

        reverse_proxy unix//run/forgejo-proxy.sock
      }

      # Pocket ID OIDC identity provider (see modules/pocket-id.nix)
      @id host id.yonathan.org
      handle @id {
        # Initial-admin bootstrap works whenever no admin exists yet (fresh
        # deploy, or a re-imaged NAS with an empty /var/lib/pocket-id).
        # Pocket ID has no flag to gate it, so anyone on the internet could
        # claim admin in that window. Only allow it from LAN/loopback
        # (private_ranges) and Tailscale (100.64.0.0/10). /setup is the SPA
        # page; POST /api/signup/setup is the API that actually creates the
        # admin (backend/internal/controller/user_signup_controller.go).
        # IPv6: LAN ULA (fd15:7ec6:256a::/48) and Tailscale (fd7a::/…) are
        # inside fc00::/7, which private_ranges already covers. Global
        # (2601:…) sources are deliberately NOT allowed: the delegated
        # prefix can be renumbered to another ISP customer, so it is not a
        # trustworthy identity. If a client ever reaches this vhost over
        # global IPv6 (would need an AAAA record first), /setup is denied;
        # use LAN IPv4, ULA, or Tailscale instead.
        @setup_public {
          path /setup* /api/signup/setup*
          not remote_ip private_ranges 100.64.0.0/10
        }
        respond @setup_public "setup is restricted to LAN/Tailscale" 403

        # Passkey logins are not brute-forceable, but one-time access codes
        # are short: rate limit their endpoints.
        rate_limit {
          zone auth_zone {
            key {remote_host}
            events 5
            window 60s

            match {
              method POST
              path /api/one-time-access-token*
            }
          }
        }

        reverse_proxy 127.0.0.1:1411
      }

      # RustDesk API/admin server (see modules/rustdesk-api.nix). Auth is
      # native to the app (password now, OIDC-only via Pocket ID once
      # bootstrapped — see the module header) — same posture as
      # Immich/Forgejo/Home Assistant/Pocket ID below, not the
      # Caddy-layer `authorize with mypolicy` pattern used for
      # unlock.yonathan.org/prometheus.yonathan.org. No IP restriction on
      # /_admin: unlike id.yonathan.org's /setup (genuinely unauthenticated,
      # no admin exists yet), /_admin here is login-gated the whole time.
      @rustdeskapi host rustdesk.yonathan.org
      handle @rustdeskapi {
        rate_limit {
          zone rustdeskapi_auth_zone {
            key {remote_host}
            events 5
            window 60s
            match {
              method POST
              path /api/login /api/admin/login
            }
          }
        }

        reverse_proxy 127.0.0.1:21114
      }

      # Home Assistant
      @homeassistant host homeassistant.yonathan.org
      handle @homeassistant {
        # Rate limit auth endpoints to prevent brute force
        rate_limit {
          zone auth_zone {
            key {remote_host}
            events 5
            window 60s

            # POST on auth endpoints
            match {
              method POST
              path /auth/login_flow*
            }
          }
        }

        reverse_proxy 127.0.0.1:8123
      }

      # Prometheus behind OIDC SSO (Google) using caddy-security
      # Mount portal endpoints (per plugin examples)
      route /auth* {
        authenticate * with myportal
      }

      # Do not apply authorizer to portal paths
      @prom_noauth {
        host prometheus.yonathan.org
        not path /auth*
      }
      handle @prom_noauth {
        route {
          authorize with mypolicy
          reverse_proxy 127.0.0.1:9090
        }
      }

      # ZFS unlock web GUI behind OIDC SSO
      @unlock_noauth {
        host unlock.yonathan.org
        not path /auth*
      }
      handle @unlock_noauth {
        # Rate limit unlock attempts (5 per 5 minutes per IP)
        rate_limit {
          zone unlock_zone {
            key {remote_host}
            events 5
            window 300s

            match {
              method POST
              path /unlock
            }
          }
        }

        route {
          authorize with mypolicy
          reverse_proxy unix//run/zfs-unlock-web.sock
        }
      }
    '';
  };
  # add a /etc/systemd/system/caddy.service.d/overrides.conf
  systemd.services.caddy = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # Provide Cloudflare API token via systemd credentials (TPM2-encrypted)
    # 1) Create /etc/secrets/cloudflare_token.cred using `systemd-creds encrypt --tpm2 -n cloudflare_token.cred ...`
    # 2) LoadCredentialEncrypted passes it to the service; systemd decrypts into $CREDENTIALS_DIRECTORY/cloudflare_token.cred
    # 3) preStart writes an EnvironmentFile read by Caddy with the token value
    serviceConfig.LoadCredentialEncrypted = [
      "cloudflare_token.cred:/etc/secrets/cloudflare_token.cred"
      # Google OIDC client credentials (TPM2-encrypted)
      "google_client_id:/etc/secrets/google_client_id"
      "google_client_secret:/etc/secrets/google_client_secret"
      # Signing key for caddy-security tokens
      "auth_sign_key:/etc/secrets/caddy_auth_sign_key.cred"
      # caddy-security portal's Pocket ID client secret (systemd-creds
      # encrypted). Named per service (caddy_*) because /etc/secrets is a
      # global namespace where every app has a "pocketid client secret".
      "caddy_pocketid_client_secret:/etc/secrets/caddy_pocketid_client_secret.cred"
    ];
    # The Pocket ID client id is not secret (rides in the browser redirect),
    # so it is a plaintext credential rather than encrypted — same reasoning
    # as grafana_oauth_client_id; it is kept out of Nix only because Pocket ID
    # mints it (a random UUID) and it is machine-specific DB state.
    serviceConfig.LoadCredential = [
      "caddy_pocketid_client_id:/etc/secrets/caddy_pocketid_client_id"
    ];
    # Use a dedicated runtime dir for caddy and place the envfile under $RUNTIME_DIRECTORY/caddy
    serviceConfig.RuntimeDirectory = "caddy";
    # Export the token directly from the decrypted credential into the environment
    # Expose credential file paths via %d, to avoid using the '@' expansion
    serviceConfig.Environment = [
      "CLOUDFLARE_API_TOKEN_FILE=%d/cloudflare_token.cred"
      "GOOGLE_CLIENT_ID_FILE=%d/google_client_id"
      "GOOGLE_CLIENT_SECRET_FILE=%d/google_client_secret"
      "AUTH_SIGN_KEY_FILE=%d/auth_sign_key"
      "POCKETID_CLIENT_ID_FILE=%d/caddy_pocketid_client_id"
      "POCKETID_CLIENT_SECRET_FILE=%d/caddy_pocketid_client_secret"
    ];
  };

  # Enable TPM2 userspace stack so systemd can decrypt TPM2-sealed credentials
  # (doesn't work yet I don't think since sudo systemd-creds encrypt --tpm2-device --name=hi - -
  # still gives warning “Credential secret file '/var/lib/systemd/credential.secret' is not located on encrypted media, using anyway.”)
  security.tpm2.enable = true;

  # Enable sound.
  # sound.enable = true;
  # hardware.pulseaudio.enable = true;

  # Enable touchpad support (enabled default in most desktopManager).
  # services.xserver.libinput.enable = true;

  # Define a user account. Don't forget to set a password with ‘passwd’.
  users.users.yonran = {
    isNormalUser = true;
    extraGroups = [
      "wheel" # Enable ‘sudo’ for the user.
      "docker"
      "cdrom" # enable dvd drive
      "owntracks-recorder" # read owntracks-recorder database
    ];
    packages = with pkgs; [
      # firefox
      # tree
      git
      iotop
      dool
      smartmontools
      iperf
    ];
    openssh.authorizedKeys.keys = [
      # 2023 work laptop
      "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCiMP5A3V3xN+/nNGjCt6dVbFyfg1EYXxLNnkyu+8Q5fIoIodinKSd26joLIeSgbl9FJ4d27Y7aKLOyUVVRpluxbdATIwtIC+yEyOj0MZbak8oZCzi2rVki+APWEOFn9x/MOa+d5phYSbOD7Xo0UbhkH2q8ffHGhv3uPXdU4xctXPxlFkvXW/3XTnhJSpn1e18NUaMSzIj8/tpzbnSwjKyefXc2/YZ1tUovNMOLIocrzu0bnY6bqDtueZleOGf6a3rjR/41FGcdv4lZVXizdjVVNAuPcEN4l3+vIHYu3ZpCFwu9HTK+W9ImsDHKIYnVPuyk1KXm6GB1G2vhppE7dPVQAJqqdzjcwLYMaWy1dlM4YMl9l2XJkwBqwB5hiaNJttP8BjDq5qCAgi0a7b+VhGFBSq8LWD+eUeTXRjOmh/65o26TvPtBa9sB0jBMok4tdt/eg40gROt9ho6vdJ+7bVtg5sRy6Z0M1qQUDQli5HIzBKzwBmYA9kIAQs9T2CveJfk= yonran@Yonathans-MacBook-Pro.local"
      # pixel 6 ConnectBot
      "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDDqxHb38PL4CRl7bbYqeQ1ekXRX45iNo9/Ocsel5ar5AH31Va0fD2iBBtV22I/tHcIv4PrGX2vbTiumeG/oTLjThcQFZkqXthFnbDYeJ8+3fdeM9LcRcbt2G1vZmn+9hOSHNWAvfufpEgahHiZjJKOTIkKvhcNOGwsGh4CX+CZ7Vp3xq+tAaHTggczpJOzEPzfH/sBgXWA9+4v7eA+Kgw0Qu+Tkm2jZZjhyRD+PKie2UbodqZpI11rmCGFbS41ftA+kpcdy1QkS/Fa76uLSsW/3ejaKCcmVQKIZlOSJFWS48GEqr+SbWP1RA9FWiR9BpfOpE6S8oRylYzrZBOlEnKn pixel6"
      # personal used M1 Macbook Pro (2026)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAII0j/WPdD7I+NQVh9uHb1uTQvtN2NWcLlYvcxF/dug0I yonran@MacBookPro.lan"
      # 2026 work Macbook Pro
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC2ADlEL1SlpFiZsfrhm76K8h3wnVFgXX9D+pAeDfq38 yonran@Yonathans-MacBook-Pro.lan"
    ];
  };
  # Samba-only user account (no shell login)
  users.users.nosiri = {
    isSystemUser = true;
    description = "Samba user nosiri";
    home = "/var/empty";
    createHome = false;
    shell = "${pkgs.shadow}/bin/nologin";
    group = "users";
  };
  security.sudo.wheelNeedsPassword = false;

  # List packages installed in system profile. To search, run:
  # $ nix search wget
  environment.systemPackages = with pkgs; [
    vim # Do not forget to add an editor to edit configuration.nix! The Nano editor is also installed by default.
    wget
    docker-compose
    jq
    ntfs3g
    tmux
    dvdbackup
  ];

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  # programs.gnupg.agent = {
  #   enable = true;
  #   enableSSHSupport = true;
  # };

  # List services that you want to enable:

  # Enable the OpenSSH daemon.
  services.openssh.enable = true;
  # disable PasswordAuthentication after we added authorizedKeys above
  # Note that root is also prohibited by another default rule in /etc/ssh/sshd_config:
  # PermitRootLogin prohibit-password
  services.openssh.settings.PasswordAuthentication = false;

  # Open ports in the firewall.
  # networking.firewall.allowedTCPPorts = [ ... ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;


  # enable wake-on-lan, but netgear router does not have a way to wake
  networking.interfaces.enp7s0u2u4.wakeOnLan.enable = true;

  # don't sleep when the lid is shut (requires reboot)
  services.logind.lidSwitchExternalPower = "ignore";

  # blank the console framebuffer after 2 min idle to power down the panel
  # backlight (the lid-close event already blanks it; this also covers the
  # lid-open-and-idle case). consoleblank defaults to 0 (disabled) here.
  boot.kernelParams = [ "consoleblank=120" ];

  # docker daemon dropped: containers run under podman (see oci-containers below),
  # the docker daemon had 0 containers/images, and nixpkgs 26.05 deprecates docker_28.
  virtualisation.podman = {
    enable = true;
    # Required for containers under podman-compose to be able to talk to each other.
    defaultNetwork.settings.dns_enabled = true;
  };

  # Add system users for Immich
  users.groups.immich = { gid = 1001; };
  users.groups.immich-db = { gid = 1002; };

  users.users.immich = {
    isSystemUser = true;
    uid = 1001;
    group = "immich";
  };

  users.users.immich-db = {
    isSystemUser = true;
    uid = 1002;
    group = "immich-db";
  };


  # Immich services will start automatically via proper systemd dependencies

  # --- Battery longevity / thermal (MacBookPro14,1 runs 24/7 on AC; see battery.md) ---
  # The internal Li-ion pack is held at 100% and warm, which ages it and risks swelling.
  # Charge is now capped at 80% via the SMC BCLM key, using the patched applesmc in
  # ./applesmc-bclm/ (the cap persists in the SMC; wiring a boot-time re-assert into this
  # config is a follow-up). The settings below are the complementary heat + monitoring
  # mitigations (details + fallback options in battery.md).
  #
  # Run the fan proactively to keep the logic board (and the adjacent battery) cooler. The fan
  # otherwise sits at 0 rpm on SMC's conservative auto curve. We ramp earlier than mbpfan's
  # defaults (55/58/78): start spinning up at 45C and reach full by 70C, so the chassis -- and
  # the battery via reduced heat-soak -- runs cooler. Auto-detected 1200-7200 rpm range. Note
  # the fan cools the CPU/heatsink, not the battery directly, so this helps the pack only
  # indirectly (a degree or two); battery temp is ultimately floored by room ambient.
  services.mbpfan.enable = true;
  services.mbpfan.lowTemp = 45;   # below this: minimum fan
  services.mbpfan.highTemp = 50;  # start ramping here
  services.mbpfan.maxTemp = 70;   # full speed at/above here
  # Optional: cap peak CPU heat (Intel turbo is currently fully on). Trade-off is slightly
  # slower CPU-bound bursts. Uncomment to limit the P-state to 80% and lower peak temps near
  # the battery:
  # systemd.tmpfiles.rules = [ "w /sys/devices/system/cpu/intel_pstate/max_perf_pct - - - - 80" ];

  # spin down spinning disks
  # https://www.reddit.com/r/NixOS/comments/751i5t/how_to_specify_that_hard_disks_should_spin_down/
  powerManagement.powerUpCommands = with pkgs; ''
    #TODO fix the quoting
    # ${bash}/bin/bash -c '${hdparm}/bin/hdparm -S 9 -B 127 $(${utillinux}/bin/lsblk -dnp -o name,rota |${gnugrep}/bin/grep \'.*\\s1\'|${coreutils}/bin/cut -d \' \' -f 1)'
  '';
  # services.udev.packages = [
  #   (pkgs.writeTextFile {
  #     name = "10-hdparm-sleep-disks.rules";
  #     destination = "/etc/udev/rules.d/10-hdparm-sleep-disks.rules";
  #     text = ''
  #       ACTION=="add", SUBSYSTEM=="usb", ATTRS{idVendor}=="<vendor>", ATTRS{idProduct}=="<product>" RUN+=""
  #     '';
  #   })
  # ];
  # extra udev rules which will be put in /etc/udev/rules.d/99-local.rules
  # for syntax see https://www.freedesktop.org/software/systemd/man/latest/udev.html
  # to list attributes of a device run sudo udevadm info -q all --attribute-walk /dev/sdd
  # to list env properties of a device run udevadm info -q property -n /dev/sdd
  # To debug: sudo udevadm test -a add $(udevadm info -q path -n /dev/sda)
  services.udev.extraRules = ''
    # to debug these events: journalctl -eu systemd-udevd.service
    SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", OPTIONS="log_level=debug"
    # ENV{DEVTYPE}=="disk": match only whole disks, not partitions (DEVTYPE=partition)
    #   DEVTYPE is set by the kernel in uevents (see sysfs(5) and /sys/block/*/uevent)
    #   https://man7.org/linux/man-pages/man5/sysfs.5.html
    # ATTR{queue/rotational}=="1": match hard drives, exclude SSDs
    # TAG+="systemd": “systemd will dynamically create device units for all kernel devices that are marked with the "systemd" udev tag”
    #   https://www.freedesktop.org/software/systemd/man/latest/systemd.device.html
    # ENV{SYSTEMD_WANTS}+="hdparm-set@.service"
    #   specify unit names that will be started
    #   empty @ means that “it will be automatically instantiated by the device's "sysfs" path”
    #   https://www.freedesktop.org/software/systemd/man/latest/systemd.device.html
    # Note: you could have used "hdparm-set@%k.service", and then specify /dev/%I in the template file,
    # but SYSTEMD_WANTS supports this alternate method
    ACTION=="add", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", ATTR{queue/rotational}=="1", TAG+="hdparmset", TAG+="systemd", ENV{SYSTEMD_WANTS}+="hdparm-set@%k.service"
    # Prevent the Intel JHL6540 Thunderbolt controller (parent of the USB NIC/HDDs) from entering runtime D3.
    # Without this, the logs show "pcieport 0000:05:04.0: Unable to change power state from D3hot to D0, device inaccessible"
    # immediately followed by "xhci_hcd 0000:07:00.0: xHCI host controller not responding, assume dead".
    # Deauthorize the Realtek RTL8153 NIC (0bda:8153) when it appears on this specific
    # uni USB-C hub (05e3:0626). Deauthorizing prevents r8152 from binding, so it can
    # never crash the shared xHCI. Scoped to this hub so r8152 still works on other ports.
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="0bda", ATTR{idProduct}=="8153", ATTRS{idVendor}=="05e3", ATTRS{idProduct}=="0626", ATTR{authorized}="0"
    # Auto-authorize the CalDigit TS3 Plus dock. The Thunderbolt security level is "user"
    # and we run no boltd, so the dock otherwise enumerates at authorized=0 -> the PCIe
    # tunnel never comes up -> no i210 NIC (enp70s0) AND the DAS never appears, so the ZFS
    # pools fail to import at boot. Scoped to this dock's TB IDs (vendor 0x3d = CalDigit,
    # device 0x11 = TS3 Plus; unique_id c8010000-0070-7718-a3c0-2d8ce8638802).
    ACTION=="add", SUBSYSTEM=="thunderbolt", ATTR{vendor}=="0x3d", ATTR{device}=="0x11", ATTR{authorized}=="0", ATTR{authorized}="1"
    ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x8086", ATTR{device}=="0x15d4", TEST=="power/control", ATTR{power/control}="on"
    # The Nov 23/24/25 failures showed the bridges (05:01/05:02/05:04, vendor 0x8086/device 0x15d3) hit D3hot first,
    # so force them to stay "on" too; otherwise the XHCI fix alone has no effect because the parent bus vanishes.
    ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x8086", ATTR{device}=="0x15d3", TEST=="power/control", ATTR{power/control}="on"
  '';
  systemd.services."hdparm-set@" = {
    description = "Set hdparm -S 24 (sleep after 2 minutes) and -B 127 (APM) on newly added disks %I";
    serviceConfig.Type = "oneshot";
    serviceConfig.ExecStart = "${hdparmSetScript} /dev/%I";
  };

  # Apply the r8152 TX-offload workaround (see r8152DisableTxOffloadScript above for the full
  # reasoning + citations) whenever the NIC appears. Same intent as the hdparm-set@ udev pattern --
  # re-tune the device on every (re)appearance -- but bound to the net device's systemd .device unit
  # instead of a udev SYSTEMD_WANTS template. We do this because, unlike block devices, network
  # interfaces are *renamed* (eth0 -> enp7s0u2u4) during the udev add event, which makes the %k
  # instance name in a SYSTEMD_WANTS rule unreliable; the .device unit only materializes under the
  # final predictable name, so binding to it fires at the right moment. wantedBy/bindsTo also re-run
  # this if the interface re-enumerates after a USB reset. enp7s0u2u4 is hardcoded to match the
  # existing reset-thunderbolt-xhci service, which assumes the same stable name.
  systemd.services.r8152-disable-tx-offload = {
    description = "Disable RTL8153 TX segmentation offloads (r8152 Tx-timeout / xHCI-death workaround)";
    bindsTo = [ "sys-subsystem-net-devices-enp7s0u2u4.device" ];
    after = [ "sys-subsystem-net-devices-enp7s0u2u4.device" ];
    wantedBy = [ "sys-subsystem-net-devices-enp7s0u2u4.device" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${r8152DisableTxOffloadScript} enp7s0u2u4";
    };
  };

  # Auto-heal the recurring Thunderbolt xHCI wedge ("xhci_hcd ... assume dead" -> DAS drops -> ZFS
  # pool suspends). The timer (below) runs the recovery script every minute; it detects the wedge by
  # reading the TB switch's downstream PCIe config space (ffff = link down), a suspended pool, or
  # all pool member disks being gone, and recovers by remove+rescan of 0000:04:00.0 (retried if no
  # disks return) followed by `zpool clear`, only rebooting if that fails. See the
  # script header for the full rationale. (Earlier versions keyed off the USB NIC disappearing and
  # always rebooted; the NIC trigger went moot once the RTL8153 was deauthorized.)
  systemd.services.reset-thunderbolt-xhci = {
    description = "Auto-recover wedged Thunderbolt xHCI (PCIe link down -> remove/rescan -> zpool clear)";
    # Backstop against the script blocking forever: if a recovery step hangs (e.g.
    # `zpool clear` stuck in uninterruptible D state when a pool is suspended mid
    # `zfs send|recv` -- observed 2026-06-13 hanging this oneshot for 40h, which also
    # blocked the timer from ever re-running), TimeoutStartSec fails the unit and
    # OnFailure reboots. 480s comfortably exceeds a healthy recovery (3 resets at up to
    # ~77s each + udevadm settle <=30s + ~12x5s clear retries + ~12x5s online retries),
    # so it only fires on a real hang.
    onFailure = [ "reboot.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = resetThunderboltXhci;
      TimeoutStartSec = 480;
    };
  };

  # Recover WiFi if brcmfmac fails to probe at boot (see restoreWifiScript above). Runs once per boot;
  # it waits for the normal probe and only resets the card if wlp2s0 is still missing, so it is a
  # no-op on healthy boots. wantedBy multi-user.target without an `after` ordering on it (the script
  # does its own wait), so it cannot deadlock the boot.
  systemd.services.restore-wifi = {
    description = "Recover Broadcom WiFi (02:00.0) if brcmfmac probe failed (MMIO ffff after a forced reboot)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-pre.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = restoreWifiScript;
    };
  };

  # Periodically check so the service notices as soon as the watchdog errors / "Pool 'firstpool' has encountered an uncorrectable I/O failure"
  # sequence begins; the service exits immediately when healthy, so this just provides fast auto-heal without a reboot.
  systemd.timers.reset-thunderbolt-xhci = {
    description = "Periodic check to auto-recover Thunderbolt USB stack";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "1min";
      AccuracySec = "30s";
    };
  };

  services.rustdesk-server = {
    enable = true;
    openFirewall = true;
    # hbbs needs a relay host to hand to clients; without it the module passes an
    # empty `--relay-servers` and hbbs refuses to start. hbbr runs on this box, so
    # advertise the public address clients use (relay port 21117 opened above).
    # rustdesk.yonathan.org (not the generic home.yonathan.org) is the single
    # hostname for all three RustDesk endpoints (ID/relay/API) — see
    # modules/rustdesk-api.nix, which reads this same relayHosts value.
    signal.relayHosts = [ "rustdesk.yonathan.org" ];
    # Enforce the server key (--key _ uses the generated id_ed25519 keypair). Without
    # this the server is an open relay: anyone who reaches it can register/relay.
    # With it, only clients configured with the public key can use the server.
    signal.extraArgs = [ "--key" "_" ];
    relay.extraArgs = [ "--key" "_" ];
  };

  services.rustdesk-api = {
    enable = true;
    # See modules/rustdesk-api.nix header for the full bootstrap sequence;
    # this must stay false until OIDC login is confirmed working for the
    # admin account, or flipping it locks you out.
    disablePwdLogin = false;
  };

  services.owntracks-recorder.enable = true;

  # ZFS unlock web GUI (socket-activated, OIDC-protected). One passphrase entry
  # unlocks both the live data and the backup pool (delegation set per dataset
  # via `zfs allow` - see modules/zfs-unlock-web.nix header).
  services.zfs-unlock-web.enable = true;
  services.zfs-unlock-web.datasets = [ "firstpool/family" "backuppool/family_backup" ];


  # Copy the NixOS configuration file and link it from the resulting system
  # (/run/current-system/configuration.nix). This is useful in case you
  # accidentally delete configuration.nix.
  # system.copySystemConfiguration = true;

  # This option defines the first version of NixOS you have installed on this particular machine,
  # and is used to maintain compatibility with application data (e.g. databases) created on older NixOS versions.
  #
  # Most users should NEVER change this value after the initial install, for any reason,
  # even if you've upgraded your system to a new NixOS release.
  #
  # This value does NOT affect the Nixpkgs version your packages and OS are pulled from,
  # so changing it will NOT upgrade your system.
  #
  # This value being lower than the current NixOS release does NOT mean your system is
  # out of date, out of support, or vulnerable.
  #
  # Do NOT change this value unless you have manually inspected all the changes it would make to your configuration,
  # and migrated your data accordingly.
  #
  # For more information, see `man configuration.nix` or https://nixos.org/manual/nixos/stable/options#opt-system.stateVersion .
  system.stateVersion = "23.11"; # Did you read the comment?

}
