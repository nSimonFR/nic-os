{
  config,
  lib,
  pkgs,
  inputs,
  outputs,
  username,
  nixos-raspberrypi,
  ...
}:
let
  blogwatcherPkg = pkgs.callPackage ../../pkgs/cli/blogwatcher.nix {
  };

  # nixos-raspberrypi's kernelboot-gen-builder.sh writes default/cmdline.txt with a raw store
  # path, which a later GC deletes: the Pi then fails to boot. Rebuild the bootloader chain with
  # a script that uses /nix/var/nix/profiles/system/init instead.
  rpiBootSrc = "${nixos-raspberrypi}/modules/system/boot/loader/raspberrypi/generational";
  rpiCfg = config.boot.loader.raspberry-pi;

  # Python patch: replace the init= line in addEntry() with a symlink-stable version
  patchScript = pkgs.writeText "patch-kernelboot.py" ''
    import sys
    src = open(sys.argv[1]).read()
    old = '    echo "$(cat "$generationPath/kernel-params") init=$generationPath/init" > "$genDir/cmdline.txt"'
    new = (
        '    local initPath="$generationPath/init"\n'
        '    if [ "$generationName" = "default" ]; then\n'
        '        initPath="/nix/var/nix/profiles/system/init"\n'
        '    fi\n'
        '    echo "$(cat "$generationPath/kernel-params") init=$initPath" > "$genDir/cmdline.txt"'
    )
    assert old in src, "Patch target not found in kernelboot-gen-builder.sh"
    open(sys.argv[1], "w").write(src.replace(old, new))
  '';

  patchedKernelbootGenBuilderSrc = pkgs.runCommand "kernelboot-gen-builder-patched.sh" { } ''
    cp ${rpiBootSrc}/kernelboot-gen-builder.sh $out
    chmod +w $out
    ${pkgs.python3}/bin/python3 ${patchScript} $out
  '';

  deviceTreeInstaller = pkgs.replaceVarsWith {
    src = "${rpiBootSrc}/install-device-tree.sh";
    isExecutable = true;
    replacements = {
      inherit (pkgs) bash;
      path = pkgs.lib.makeBinPath [ pkgs.coreutils ];
      firmware = rpiCfg.firmwarePackage;
    };
  };

  kernelbootGenBuilder = pkgs.replaceVarsWith {
    src = patchedKernelbootGenBuilderSrc;
    isExecutable = true;
    replacements = {
      inherit (pkgs) bash;
      path = pkgs.lib.makeBinPath [ pkgs.coreutils ];
      installDeviceTree =
        let
          args = lib.optionalString (!rpiCfg.useGenerationDeviceTree) " -r";
        in
        "${deviceTreeInstaller}${args}";
    };
  };

  firmwareInstaller = pkgs.replaceVarsWith {
    src = "${rpiBootSrc}/install-firmware.sh";
    isExecutable = true;
    replacements = {
      inherit (pkgs) bash;
      path = pkgs.lib.makeBinPath [ pkgs.coreutils ];
      firmware = rpiCfg.firmwarePackage;
      configTxt = rpiCfg.configTxtPackage;
    };
  };

  patchedBootloader = pkgs.replaceVarsWith {
    src = "${rpiBootSrc}/nixos-generations-builder.sh";
    isExecutable = true;
    replacements = {
      inherit (pkgs) bash;
      path = pkgs.lib.makeBinPath [
        pkgs.coreutils
        pkgs.gnused
      ];
      installFirmwareBuilder = firmwareInstaller;
      inherit (rpiCfg) nixosGenerationsDir;
      nixosGenBuilder = kernelbootGenBuilder;
    };
  };
in
{
  # nixos-raspberrypi builds its (cached) kernel on 26.05 nixpkgs, which lacks the
  # `buildDTBs` and `target` attributes 26.11 modules read (nvmd/nixos-raspberrypi#201).
  # Add them as passthru with 26.05's values: the kernel derivation is unchanged.
  boot.kernelPackages =
    nixos-raspberrypi.packages.${pkgs.stdenv.hostPlatform.system}.linuxPackages_rpi5.extend
      (
        _: super: {
          kernel = super.kernel.overrideAttrs (old: {
            passthru = old.passthru or { } // {
              target = "Image";
              buildDTBs = true;
            };
          });
        }
      );
  # Override the bootloader installer (nixos-raspberrypi sets mkOverride 60;
  # mkForce = priority 50 wins) with the patched version built above.
  system.build.installBootLoader = lib.mkForce "${patchedBootloader} -g ${toString rpiCfg.configurationLimit} -f ${rpiCfg.firmwarePath} -c";

  # nixos-raspberrypi conflicts with nixpkgs' rename.nix.
  disabledModules = [ "rename.nix" ];

  imports = with nixos-raspberrypi.nixosModules; [
    (lib.mkAliasOptionModule [ "environment" "checkConfigurationOptions" ] [ "_module" "check" ])
    raspberry-pi-5.base
    raspberry-pi-5.page-size-16k
    raspberry-pi-5.bluetooth
    ../../common/nixos.nix # baseline shared with BeAsT
    ./lib/socket-activate.nix
    ./lib/service-registration.nix
    ./lib/pg-role.nix
    ./lib/mcp-server.nix
    ./secrets.nix
    ./home-assistant
    ./platform
    ./network
    ./security
    ./agents
    ./finance
    ./media
    ./knowledge
    ./life
    ./messaging
    # 10.7.0.1/32 is SideStore's fixed "computer" address, hairpinned back to the phone by
    # sidestore-reflector.nix. The tailnet-mitm routes are not here: their VIPs change, so
    # tailnet-mitm.nix merges them in at runtime.
    (import ../../shared/tailscale.nix {
      role = "server";
      enableSSH = true;
      advertiseExitNode = true;
      advertiseRoutes = [ "10.7.0.1/32" ];
    })
  ];

  boot.loader.raspberry-pi.bootloader = "kernel";

  # Force USB mass storage mode for Realtek RTL9210 NVMe-over-USB adapter.
  # Without this quirk the kernel uses UAS which breaks enumeration on RPi5.
  # usbcore.autosuspend=-1: disable USB autosuspend globally to prevent the
  # RTL9210 root disk from entering suspend and hanging on resume (which causes
  # catastrophic IO wait / system freeze).
  boot.kernelParams = [
    "usb-storage.quirks=0bda:9210:u"
    "usbcore.autosuspend=-1"
  ];

  # Hardware watchdog: if the system freezes (e.g. IO wait from USB disk hang),
  # the BCM2835 watchdog reboots after 60s of silence. The hardware maximum is
  # ~16 s; above it the kernel pings the chip itself (watchdog_dev.c). At 30s a
  # memory stall reset the Pi before psi-oom finished (5 resets 2026-12-06..08).
  systemd.watchdog.runtimeTime = "60s";

  # 4 GiB of RAM for many services; these prevent swap storms that hang the box.
  # - swappiness 150: prefer zram over evicting hot page cache.
  # - overcommit_memory 0: refuse hopeless allocations early.
  # - watermark_scale_factor 50: wake kswapd at ~20 MiB free instead of ~4.
  # - vfs_cache_pressure 50: keep dentries and inodes longer.
  boot.kernel.sysctl = {
    "vm.swappiness" = 150;
    # Redis NixOS module also sets this to "1"; mkForce overrides it.
    # overcommit=0 (heuristic) is safe for our small Redis instances.
    "vm.overcommit_memory" = lib.mkForce 0;
    "vm.watermark_scale_factor" = 50;
    # Boosted reclaim (default 15000) evicts file cache only, and with MGLRU's
    # min_ttl it raised `kswapd0 invoked oom-killer` with ~500 MiB free (17 kills
    # 2026-12-08, mm/vmscan.c lru_gen_age_node). Compaction failed anyway.
    "vm.watermark_boost_factor" = 0;
    "vm.vfs_cache_pressure" = 50;
    # nixpkgs sets 33 because its `isYes "ARM64_16K_PAGES"` check returns
    # false against the nixos-raspberrypi kernel (its config isn't exposed
    # the standard way). The RPi5 kernel actually has 16K pages + 47-bit VA
    # → ARCH_MMAP_RND_BITS_MAX=30, so writing 33 fails with EINVAL and
    # crashes systemd-sysctl. Force the kernel's true max.
    "vm.mmap_rnd_bits" = lib.mkForce 30;
    # dirty_ratio 20% (~800 MB) let a store unpack flush in bursts long enough
    # to starve PID 1 past the 30s watchdog (2026-10-23); keep writeback steady.
    "vm.dirty_bytes" = 134217728;
    "vm.dirty_background_bytes" = 33554432;
  };

  # ── OOM management ────────────────────────────────────────────────────────
  # One killer: platform/psi-oom.nix acts on the PSI stall itself. earlyoom
  # (MemAvailable never showed thrash) and systemd-oomd (no monitored cgroup)
  # are off. MGLRU min_ttl_ms is 0 (the kernel default; written so a switch
  # resets the old 1000 without a reboot): at 1000 kswapd called the OOM killer
  # with RAM free (see vm.watermark_boost_factor).
  systemd.tmpfiles.settings.mglru-min-ttl."/sys/kernel/mm/lru_gen/min_ttl_ms".w.argument = "0";
  services.earlyoom.enable = false;
  systemd.oomd.enable = false;

  # Headless server — blacklist vc4 GPU driver to prevent silent CPU stall
  # when accessing uninitialized HDMI registers (firmware doesn't init HSM clock
  # without a monitor connected, causing vc4_hdmi_runtime_resume to hang).
  boot.blacklistedKernelModules = [ "vc4" ];

  networking = {
    useNetworkd = true;
    wireless.iwd = {
      enable = false;
    };
  };

  # Cyrus — Linear coding-agent.
  # Model (opus), ultracode mode, and the managed repository set are configured
  # as defaults in ./agents/cyrus.nix (single-host bespoke module). Override there.
  services.cyrus.enable = true;

  # Transparent interception for these devices (tailnet-mitm.nix). Sumeria's
  # target lives in sumeria-mitm.nix.
  services.tailnet-mitm.clients = [
    "100.112.22.60" # nPhone
    (import ../../shared/nbookpro-tailnet.nix).ip # MacBook Pro
  ];
  # Apps calling openrouter.ai's API directly are served by tiny-llm-gate.
  services.tailnet-mitm.targets.openrouter = {
    hosts = [ "openrouter.ai" ];
    allowHosts = "^openrouter\\.ai:";
    addon = "${./scripts/lib/nicos_scripts/mitm/openrouter.py}";
    nativeArgs = [
      "--openrouter-gate"
      "127.0.0.1:4001"
    ];
    ipv6 = true;
  };

  # Cap journal size to reduce RSS and disk usage on 4 GB RPi5
  services.journald.settings.Journal = {
    SystemMaxUse = "500M";
    RuntimeMaxUse = "20M";
  };

  users.users.root.hashedPassword = "$6$2l0dzdBCwOb5a4c7$zKxnFzxOblPypU4F5c2PYMETNxedNyqvTA8u2KOpmpJ9Iwtw7B0.UMZFL7LNDlExhyjSbGWKQnEIn8ja2ZfTi.";

  users.users.${username} = {
    # No "wheel": no sudo, no polkit admin. Agents run as this user, and root
    # reads every agenix secret. Deploys come from CI (cachix-agent.nix).
    # No "systemd-journal" (system logs carry secrets) and no "nextcloud" (it
    # reads Nextcloud's config.php): /mnt/data/cloud is a per-user ACL instead,
    # see nextcloud-files-owner. A group change needs a user-session restart.
    extraGroups = [
      "video"
      "networkmanager"
    ];
  };

  # Fallback for SSH sessions where pam_systemd doesn't propagate XDG_RUNTIME_DIR
  # (non-PTY SSH, Tailscale SSH, etc.). Required for agenix secrets at $XDG_RUNTIME_DIR/agenix/.
  environment.extraInit = ''
    if [ -z "$XDG_RUNTIME_DIR" ]; then
      export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    fi
  '';

  environment.systemPackages = with pkgs; [
    nicos-scripts # hand-run CLIs (immich-adopt, sure-derive-rules, …)
    vim
    wget
    usbutils
    tree
    ethtool
    wakeonlan
    sqlite # SQL database for structured data storage
    blogwatcherPkg
    hydroxide
    immich-cli
    dnsutils # dig, nslookup
    smartmontools
  ];

  # Headless box: gpg-agent doubles as the SSH agent (BeAsT uses Bitwarden's).
  programs.gnupg.agent.enableSSHSupport = true;

  # Onboard Bluetooth: no local consumer since the BLE scale bridge went
  # (2026-11); Home Assistant's default_config still loads its integration.
  # The raspberry-pi-5.bluetooth module enables it without mkDefault, so keep an
  # explicit mkForce to control the final value from here.
  hardware.bluetooth.enable = lib.mkForce true;

  fileSystems = {
    "/boot/firmware" = {
      device = "/dev/disk/by-label/FIRMWARE";
      fsType = "vfat";
      options = [
        "noatime"
        "noauto"
        "x-systemd.automount"
        "x-systemd.idle-timeout=1min"
      ];
    };
    "/" = {
      device = "/dev/disk/by-label/NIXOS_SSD";
      fsType = "ext4";
      options = [ "noatime" ];
    };
    "/home" = {
      device = "/dev/disk/by-label/HOME_SSD";
      fsType = "ext4";
      options = [
        "noatime"
        "nofail"
      ];
    };
    "/mnt/data" = {
      device = "/dev/disk/by-label/DATA_HDD";
      fsType = "ext4";
      options = [
        "noatime"
        "nofail"
      ];
    };
  };

  # APM 128 let the DATA_HDD park its heads ~5M times (rated ~600k); 254 stops that.
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", ENV{ID_SERIAL}=="Hitachi_HTS547575A9E384_J2540054F3M9HE", RUN+="${pkgs.smartmontools}/bin/smartctl -s apm,254 -d sat /dev/%k"
  '';

  # The root SSD's RTL9210 adapter supports UNMAP but does not announce it (LBPME=0), so Linux
  # never trimmed the disk. Turn it on around the weekly fstrim only, in 128 MiB commands: the
  # setup tested on 2026-12-29 (scratch files, then / and /home, checksums unchanged).
  systemd.services.fstrim.serviceConfig =
    let
      setMode = pkgs.writeShellScript "root-ssd-unmap" ''
        for disk in /sys/block/sd*; do
          read -r vendor < "$disk/device/vendor"
          [[ "$vendor" == "HP SSD"* ]] || continue
          echo "$1" > "$disk"/device/scsi_disk/*/provisioning_mode
          if [ "$1" = unmap ]; then echo 134217728 > "$disk/queue/discard_max_bytes"; fi
        done
      '';
    in
    {
      # "+": the unit's sandbox makes /sys read-only.
      ExecStartPre = "+${setMode} unmap";
      ExecStopPost = "+${setMode} full";
    };

  zramSwap = {
    memoryPercent = 200; # 200% of 4 GiB ≈ 8 GiB virtual; actual RAM bounded by zstd compression (~3-4x)
    memoryMax = 10 * 1024 * 1024 * 1024;
  };

  # The base Nix settings come from ../../common/nixos.nix. CI builds the system, so the daemon
  # here only substitutes, runs GC and serves `nix fmt` and remote builds; it yields to the
  # services. One job on two cores with a MemoryMax: a remote npm build once made the watchdog
  # reset the Pi (2026-12-19). No MemoryHigh: its throttling would set off psi-oom. Not
  # max-jobs = 0: that refuses `nix fmt`'s trivial builds.
  nix.daemonCPUSchedPolicy = "idle";
  nix.daemonIOSchedClass = "idle";
  systemd.services.nix-daemon.serviceConfig = {
    MemoryMax = "1G";
    MemorySwapMax = "512M";
  };
  nix.settings = {
    # rpi5 kernel/firmware are prebuilt on nixos-raspberrypi's Cachix; the rest
    # of the system is built by deploy-rpi5.yml and pushed to nsimon-nicos, which
    # the cachix-agent then downloads from.
    substituters = [
      "https://cache.nixos.org"
      "https://nixos-raspberrypi.cachix.org"
      "https://nsimon-nicos.cachix.org"
    ];
    trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWQnrDg8a8NLFkBE/eCiST04Xhd00="
      "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
      "nsimon-nicos.cachix.org-1:Tu8TcLIpv9Kx+oiyyMkB0Y2KKPYNoc0Ni9E+s/p7LxY="
    ];
    # Default 16. The 26.05 deploy (1887 paths) hit the 30s watchdog at 16 and
    # again at 2, leaving 0-byte files in the store; 1 (plus vm.dirty_bytes in
    # boot.kernel.sysctl) held.
    max-substitution-jobs = 1;
    max-jobs = 1;
    cores = 2;
    # mkAfter so this lands behind common/nixos.nix's [ "nix-command" "flakes" ]
    # rather than in front of it: the list is rendered verbatim into nix.conf, so
    # the order is part of the system derivation even though nix treats the
    # features as a set.
    experimental-features = lib.mkAfter [
      # crates.io's /api/v1/.../download endpoint now 403s the default
      # curl/X.Y.Z User-Agent. fetchurl lists NIX_CURL_FLAGS in its
      # impureEnvVars, but nix 2.31 only honours `impure-env` from
      # nix.conf when this experimental feature is enabled.
      "configurable-impure-env"
    ];
    # impure-env values are space-separated, so the value itself cannot
    # contain a space — use curl's `--option=value` syntax instead of
    # `--option value` so the whole UA token survives parsing.
    impure-env = "NIX_CURL_FLAGS=--user-agent=nixpkgs-fetchurl";
    # A trusted user is root-equivalent for the daemon (see users.users above).
    trusted-users = [ "root" ];
    # Below 30 GiB free during a build or substitution, collect dead paths until 50 GiB are free:
    # a nixpkgs bump unpacks ~22 GiB at once. Old generations are dropped by nix.gc below. If a
    # deploy already lacks space, run `sudo nix-collect-garbage --delete-older-than 3d` on the Pi,
    # then rerun the deploy-rpi5 workflow with force=true.
    min-free = 30 * 1024 * 1024 * 1024;
    max-free = 50 * 1024 * 1024 * 1024;
    # Keep the build-time closure of live GC roots (the running system) alive so
    # GC never evicts the expensive-to-rebuild inputs of our custom flake
    # packages — chiefly reactive-resume's pnpm-deps FOD, but also airtrail /
    # gramps-web / ryot. These aren't on cache.nixos.org (custom
    # flakes; garnix cache is dead), so once evicted the 3.9 GB Pi rebuilds them
    # from source — slow, and a real OOM/disk-thrash risk. keep-derivations pins
    # the .drvs of the current system; keep-outputs pins their output paths.
    keep-outputs = true;
    keep-derivations = true;
    # Build heavy node_modules (reactive-resume, hermes) on /mnt/data (686 GB)
    # instead of root's nearly-full /tmp, so a big build can't ENOSPC the 171 GB
    # root disk mid-switch. Dir ensured by the tmpfiles rule below.
    build-dir = "/mnt/data/nix-build";
  };

  # 0755 (not 1777): nix's build-dir security check rejects a world-writable dir.
  systemd.tmpfiles.rules = [ "d /mnt/data/nix-build 0755 root root -" ];

  # Three days: this 171 GB disk also keeps every custom flake's build closure. Seven days kept
  # 41 generations and left 18 GB free, under min-free, so every deploy ran useless auto-GCs
  # (2026-11-26). Daily, because the Pi deploys several times a day.
  nix.gc.options = "--delete-older-than 3d";
  # A GC during a memory stall got Home Assistant SIGKILLed (2026-12-08):
  # skip the run while PSI full is above 10 % over the last minute.
  systemd.services.nix-gc.unitConfig.ConditionMemoryPressure = "10%/1min";
  # 05:15, after the 03:00-04:30 backups: the midnight run stalled memory for
  # 9.5 min on 2026-12-08 and psi-oom killed Home Assistant in it.
  nix.gc.dates = lib.mkForce "05:15";
  systemd.services.nix-gc.serviceConfig = {
    Nice = 19;
    IOSchedulingClass = "idle";
    CPUSchedulingPolicy = "idle";
  };

  # Tailscale Serve + Funnel are now managed declaratively via TS_SERVE_CONFIG.
  # See tailscale-serve.nix.

  # OOM cascade on 2026-05-01 09:36-09:39 killed user@1001 (no Restart= in the
  # nixpkgs template), leaving every --user service (picoclaw / Telegram bot,
  # gpg-agent, user dbus) dead until manually restarted. Auto-recover instead.
  # StartLimitBurst caps respawns so a real memory leak doesn't loop forever.
  systemd.services."user@" = {
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = "5s";
    };
    unitConfig = {
      StartLimitIntervalSec = "5min";
      StartLimitBurst = 3;
    };
  };

}
