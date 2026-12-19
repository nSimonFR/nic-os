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
  mapperName = "zram-writeback";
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
    # THP faults in a whole boot. Off, min_free_kbytes is the 64 MiB set below
    # and ~135 MiB go back to the services.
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
    # THP off drops min_free_kbytes from 199 MiB to the ~8 MiB default; keep a
    # floor for atomic allocations (network RX, USB storage) during swap storms.
    "vm.min_free_kbytes" = 65536;
  };

  # Before the memory cgroup, systemd never saw an OOM kill inside a unit. With
  # it, the default OOMPolicy=stop would stop the whole unit when the kernel
  # kills one process: for t3code every agent session at once, for hermes or
  # cyrus the agent along with its Chromium. Let the unit carry on instead.
  systemd.settings.Manager.DefaultOOMPolicy = "continue";

  # The USB bridges set read_ahead_kb to 1024 (HDD) and 2048 (SSD). Under
  # thrash (168 M file refaults in 17 h, 2026-12-04) each refault read up to
  # 2 MiB that evicted the next working set. 128 is the kernel default.
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sd[a-z]", ATTR{queue/read_ahead_kb}="128"
  '';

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
  #
  # Written-back pages are stored uncompressed and can hold decrypted secrets,
  # so the file sits under plain dm-crypt with a random key per boot (as NixOS
  # randomEncryption swap does): nothing on it is readable after a reboot.
  # PartOf: a restart of the zram setup resets zram0, which drops the backing
  # device, so this is restarted with it.
  systemd.services.zram-writeback-device = {
    description = "Attach an encrypted SSD backing file to zram0 for idle-page writeback";
    unitConfig = {
      DefaultDependencies = false;
      RequiresMountsFor = backingDir;
    };
    after = [ "dev-zram0.device" ];
    before = [ "systemd-zram-setup@zram0.service" ];
    wantedBy = [ "systemd-zram-setup@zram0.service" ];
    partOf = [ "systemd-zram-setup@zram0.service" ];
    path = [
      pkgs.coreutils
      pkgs.util-linux
      pkgs.cryptsetup
      pkgs.kmod
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStop = pkgs.writeShellScript "zram-writeback-device-stop" ''
        ${pkgs.cryptsetup}/bin/cryptsetup close ${mapperName} 2>/dev/null || true
        ${pkgs.util-linux}/bin/losetup -j ${backingImg} -O NAME -n | while read -r d; do
          ${pkgs.util-linux}/bin/losetup -d "$d"
        done
      '';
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
      modprobe dm_crypt
      cryptsetup open --type plain --cipher aes-xts-plain64 --key-size 512 \
        --key-file /dev/urandom "$dev" ${mapperName}
      echo /dev/mapper/${mapperName} > ${zram}/backing_dev
      echo "zram0 backing device: /dev/mapper/${mapperName} on $dev (${backingImg})"
    '';
  };

  # Each pass writes back the pages marked idle by the previous one that were
  # not read since (so idle for at least an hour), idle ones first so they get
  # the budget, then incompressible idle ones, then marks everything idle again. writeback_limit counts 4 KiB units
  # whatever the page size.
  systemd.services.zram-writeback = {
    description = "Write zram pages idle for an hour to the SSD backing file";
    unitConfig.ConditionPathExists = "${zram}/backing_dev";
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
      echo idle > $z/writeback 2>/dev/null || true
      echo huge_idle > $z/writeback 2>/dev/null || true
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

  # KSM was on for t3code's sessions: general_profit 0.9 MiB on 2026-12-08, for
  # ksmd scanning at ~8 MB/s. Off; written so a switch stops ksmd without a reboot.
  systemd.tmpfiles.settings.ksm-off."/sys/kernel/mm/ksm/run".w.argument = "0";

  # ── Core protection ─────────────────────────────────────────────────────────
  # Reclaim takes everyone else's pages before these. MemoryMin is never
  # reclaimed, MemoryLow only when nothing unprotected is left. A child's
  # protection is capped by its parent's, and system.slice had none, so
  # home-assistant's MemoryLow (300M) was void until this slice carried it.
  # Sized at ~1.5x each unit's working set (PSS, 2026-12-08).
  systemd.slices.system.sliceConfig = {
    MemoryMin = "48M";
    MemoryLow = "600M";
  };
  # PID 1 lives in init.scope, outside system.slice, and had no protection:
  # 1.4 MiB of it was in zram 15 min after a boot (2026-12-10). It pets the
  # watchdog. On 2026-12-10 systemd logged nothing from 09:40:25 and the Pi
  # reset at ~09:41:20, while psi-oom's trigger (then full 4 s/10 s) first fired at
  # 09:41:09: PID 1 was stuck before the stall was `full`. ~39 MiB in use.
  systemd.packages = [
    (pkgs.writeTextDir "etc/systemd/system/init.scope.d/memory-min.conf" ''
      [Scope]
      MemoryMin=48M
    '')
  ];
  systemd.services.sshd.serviceConfig.MemoryMin = "8M";
  systemd.services.systemd-journald.serviceConfig.MemoryMin = "24M";
  systemd.services.psi-oom.serviceConfig.MemoryMin = "16M";
  systemd.services.tailscaled.serviceConfig.MemoryLow = "80M";
  systemd.services.blocky.serviceConfig.MemoryLow = "64M";
  systemd.services.postgresql.serviceConfig.MemoryLow = "64M";
  systemd.services.nginx.serviceConfig.MemoryLow = "16M";
}
