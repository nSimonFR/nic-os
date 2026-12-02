# RAM tuning for the 4 GiB Pi, on top of the VM sysctls in configuration.nix.
# Measured 2026-12-02: 2.25 GiB resident + 5.26 GiB in zram (4.8:1), PSI full
# 13-15 % for hours, 15 watchdog resets in 26 h.
{
  lib,
  pkgs,
  ...
}:
let
  zram = "/sys/block/zram0";
  backingDir = "/var/lib/zram-writeback";
  backingImg = "${backingDir}/backing.img";
  # At least the zram disksize (7.9 GiB): a page written back is stored
  # uncompressed. On the SSD root (48 GiB free), never the worn HDD.
  backingGiB = 8;
  # Per hourly pass, so at most ~6 GiB a day of SSD writes.
  writebackMiBPerPass = 256;
in
{
  boot.kernelParams = [
    # THP is `madvise` by default, and with 16K pages a PMD huge page is 32 MiB:
    # khugepaged raises min_free_kbytes to 199 MiB for it, so the zone
    # watermarks keep min 199 / low 248 / high 298 MiB free at all times, for 27
    # THP faults in a whole boot. Off, min_free_kbytes falls back to the
    # kernel's default (~8 MiB for 4 GiB) and ~250 MiB go back to the services.
    "transparent_hugepage=never"
    # The firmware injects cgroup_disable=memory (/chosen/bootargs), which made
    # every MemoryMax/MemoryHigh here a silent no-op. The kernel has
    # CONFIG_MEMCG=y, and cgroup_enable= is handled after it, so this, appended
    # to cmdline.txt behind the firmware's arguments, wins. Check after boot:
    # `grep memory /sys/fs/cgroup/cgroup.controllers`.
    # What it changes: the existing caps are enforced (they push a unit's cold
    # pages into zram once it passes them, and OOM-kill inside the unit only if
    # reclaim fails), `systemctl status` shows real memory per unit, and
    # memory.reclaim / systemd-oomd become usable.
    "cgroup_enable=memory"
  ];

  boot.kernel.sysctl = {
    # Swap readahead of 2^3 pages suits a disk; zram reads one page as cheaply
    # as eight, and each extra page is RAM taken for a guess.
    "vm.page-cluster" = 0;
  };

  # ── zram writeback ─────────────────────────────────────────────────────────
  # zram keeps every swapped page in RAM, compressed: 1.1 GiB of RAM for 5.3
  # GiB of pages, much of it never read again. With a backing device, pages
  # left idle for an hour go to the SSD and free their RAM; a later read comes
  # from the SSD instead of failing. The kernel has CONFIG_ZRAM_WRITEBACK.
  #
  # zram takes a backing device only before its disksize is set, so this runs
  # ahead of zram-generator at boot (the setting lands at the next boot). It is
  # wanted, not required: if it fails, zram swap comes up as before without
  # writeback. zramSwap.writebackDevice is not used because zram-generator
  # fails the whole device when that path is missing.
  systemd.services.zram-writeback-device = {
    description = "Attach an SSD backing file to zram0 for idle-page writeback";
    unitConfig = {
      DefaultDependencies = false;
      RequiresMountsFor = backingDir;
    };
    after = [ "dev-zram0.device" ];
    before = [ "systemd-zram-setup@zram0.service" ];
    wantedBy = [ "systemd-zram-setup@zram0.service" ];
    path = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -eu
      # Already initialised (started on a running system): leave it alone.
      if [ "$(cat ${zram}/disksize)" != 0 ]; then
        echo "zram0 is already set up; writeback starts at the next boot"
        exit 0
      fi
      mkdir -p ${backingDir}
      chmod 0700 ${backingDir}
      want=$(( ${toString backingGiB} << 30 ))
      if [ "$(stat -c %s ${backingImg} 2>/dev/null || echo 0)" != "$want" ]; then
        rm -f ${backingImg}
        fallocate -l "$want" ${backingImg}
        chmod 0600 ${backingImg}
      fi
      # Direct I/O keeps written-back pages out of the page cache, which would
      # otherwise put them straight back in RAM.
      dev=$(losetup --find --show --direct-io=on ${backingImg})
      echo "$dev" > ${zram}/backing_dev
      echo "zram0 backing device: $dev (${backingImg})"
    '';
  };

  # Each pass writes back the pages marked idle by the previous one that were
  # not read since (so idle for at least an hour), plus incompressible ones,
  # then marks everything idle again. writeback_limit counts 4 KiB units
  # whatever the page size.
  systemd.services.zram-writeback = {
    description = "Write zram pages idle for an hour to the SSD backing file";
    path = [ pkgs.coreutils ];
    serviceConfig = {
      Type = "oneshot";
      Nice = 19;
      IOSchedulingClass = "idle";
    };
    script = ''
      z=${zram}
      if [ "$(cat $z/backing_dev)" = none ]; then
        echo "zram0 has no backing device; nothing to do"
        exit 0
      fi
      echo 1 > $z/writeback_limit_enable
      echo ${toString (writebackMiBPerPass * 256)} > $z/writeback_limit
      # Both fail with EIO once the budget is spent or nothing matches.
      echo huge > $z/writeback 2>/dev/null || true
      echo idle > $z/writeback 2>/dev/null || true
      echo all > $z/idle
      # bd_stat: pages on the backing device, read back, written (4 KiB units).
      echo "bd_stat: $(cat $z/bd_stat)  mm_stat: $(cat $z/mm_stat)"
    '';
  };
  systemd.timers.zram-writeback = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "1h";
      OnUnitActiveSec = "1h";
    };
  };

  # ── KSM ───────────────────────────────────────────────────────────────────
  # Merges identical anonymous pages of processes that opted in (MemoryKSM=yes
  # on their unit, e.g. t3code: several Claude sessions and their Code Mode
  # servers run the same Node bundles). Nothing else is scanned. 200 ms between
  # scans of 100 pages is ~8 MB/s of scanning. Measure with
  # /sys/kernel/mm/ksm/general_profit and drop it if that stays near 0.
  hardware.ksm = {
    enable = true;
    sleep = 200;
  };
}
