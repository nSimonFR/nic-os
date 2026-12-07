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

  # Fix nixos-raspberrypi bug: kernelboot-gen-builder.sh writes default/cmdline.txt
  # with a hardcoded nix store path instead of a profile symlink, causing boot failure
  # after nix GC deletes the store path (weekly GC).
  #
  # Root cause: the "default" entry receives $generationPath as the raw store path
  # (e.g. /nix/store/…-nixos-system-rpi5-…), while numbered entries receive the
  # stable profile symlink (/nix/var/nix/profiles/system-N-link). We rebuild the
  # full bootloader chain from nixos-raspberrypi source with a patched
  # kernelboot-gen-builder.sh that uses /nix/var/nix/profiles/system/init for the
  # "default" entry instead of the GC-able store path.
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

  # Workaround for nixpkgs 25.11 rename.nix <-> nixos-raspberrypi conflict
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
    # Tailscale with server features (subnet routing, SSH, exit node)
    # Subnet routes advertised through RPi5:
    #   - 10.7.0.1/32: SideStore's fixed "virtual computer" address. Advertising
    #     it lets the phone reach 10.7.0.1 over the tailnet; sidestore-reflector.nix
    #     then hairpins that traffic back so SideStore refreshes with no on-device VPN.
    # The tailnet-mitm routes (Sumeria, openrouter.ai) are NOT listed here: their
    # VIPs change, so tailnet-mitm.nix's route-update unit resolves them and merges
    # them into this list at runtime. (34.117.84.152/32 used to
    # live here for the old api.lydia-app.com — dead since the 2026-09-08 move.)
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
  # the BCM2835 watchdog will reboot automatically after 30s of silence.
  systemd.watchdog.runtimeTime = "30s";

  # ── VM / memory pressure tuning ────────────────────────────────────────────
  # RPi5 has 4 GiB RAM and runs many services; these settings prevent hang-
  # inducing swap storms:
  # - swappiness 150: prefer zram (in-RAM compressed swap, near-zero I/O cost)
  #   over evicting hot page cache. Values >100 are valid on kernel ≥5.8.
  # - overcommit_memory 0: heuristic limit (≈ RAM + swap × ratio) instead of
  #   unconditional "yes", so allocations that can never be satisfied are
  #   refused early rather than causing a late-stage OOM hang.
  # - watermark_scale_factor 50: wake kswapd at ≈0.5% free (≈20 MiB) vs the
  #   default 0.1% (≈4 MiB), giving the reclaimer more runway before the
  #   system stalls waiting for free pages.
  # - vfs_cache_pressure 50: retain dentries/inodes longer under pressure,
  #   reducing metadata I/O on the SD card.
  boot.kernel.sysctl = {
    "vm.swappiness" = 150;
    # Redis NixOS module also sets this to "1"; mkForce overrides it.
    # overcommit=0 (heuristic) is safe for our small Redis instances.
    "vm.overcommit_memory" = lib.mkForce 0;
    "vm.watermark_scale_factor" = 50;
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
  # earlyoom predates the memory cgroup (the firmware's cgroup_disable=memory,
  # overridden in platform/memory.nix): it only needs /proc/meminfo and
  # proactively sends SIGTERM to the highest-RSS process before free memory
  # hits zero and the system freezes waiting for the hardware watchdog.
  # earlyoom misses thrash: MemAvailable read ~35% at 130 MB/s zram swap-in and
  # load 19, and 8 watchdog resets (2026-11-01..04) had no earlyoom trigger.
  # min_ttl_ms=1000 never fired (oldest generation ~28 s old at load 12, 5 more
  # resets 2026-11-05/06); platform/psi-oom.nix acts on the stall instead.
  systemd.tmpfiles.settings.mglru-min-ttl."/sys/kernel/mm/lru_gen/min_ttl_ms".w.argument = "1000";

  services.earlyoom = {
    enable = true;
    # Gate on memory alone (swap = 100 is always met): the 7.9G zram swap never
    # got under 20% free before the box froze, so the mem-AND-swap gate never
    # fired — 7 watchdog resets 2026-09-20..22.
    # 15/8 sat at the idle floor: 26 kills on 2026-10-02, mostly Immich cold
    # starts killed ~1s after boot.
    freeMemThreshold = 10;
    freeMemKillThreshold = 5;
    freeSwapThreshold = 100;
    freeSwapKillThreshold = 100;
    extraArgs = [
      # Prefer expendable heavy processes: immich transcoding/API and ffmpeg.
      "--prefer"
      "(immich|ffmpeg)"
      # Protect critical infrastructure from being the first killed.
      "--avoid"
      "(postgres|redis-server|blocky|nginx|tailscaled|sshd|journald|hass)"
    ];
  };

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

  # Cyrus — Linear coding-agent. Placeholder secrets are committed (cyrus
  # itself will reject Linear OAuth until they're replaced), but the build +
  # service + funnel pipeline is exercised end-to-end. Replace the three
  # cyrus-linear-*.age files with real values from the Linear OAuth app and
  # `systemctl restart cyrus`.
  # Model (opus), ultracode mode, and the managed repository set are configured
  # as defaults in ./agents/cyrus.nix (single-host bespoke module). Override there.
  services.cyrus.enable = true;

  # Transparent interception for these devices (tailnet-mitm.nix). Sumeria's
  # target lives in sumeria-mitm.nix.
  services.tailnet-mitm.clients = [
    "100.112.22.60" # nPhone
    "100.78.185.89" # MacBook Pro
  ];
  # Apps calling openrouter.ai's API directly are served by tiny-llm-gate.
  services.tailnet-mitm.targets.openrouter = {
    hosts = [ "openrouter.ai" ];
    allowHosts = "^openrouter\\.ai:";
    addon = "${pkgs.nicos-scripts}/${pkgs.python3.sitePackages}/nicos_scripts/mitm/openrouter.py";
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
    # The shared key comes from ../../common/nixos.nix; this one is Pi-only, and
    # mkAfter keeps it second in authorized_keys as it has always been.
    # Comment field only — labelled for the retired OpenClaw agent (ADR 0001);
    # the key itself is unchanged and still in use.
    openssh.authorizedKeys.keys = lib.mkAfter [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIoO5ICofBCfox+M2Uz91qBRF794BwHhQJBL/9dSZahr nsimon@rpi5-agent"
    ];
  };

  # Fallback for SSH sessions where pam_systemd doesn't propagate XDG_RUNTIME_DIR
  # (non-PTY SSH, Tailscale SSH, etc.). Required for agenix secrets at $XDG_RUNTIME_DIR/agenix/.
  environment.extraInit = ''
    if [ -z "$XDG_RUNTIME_DIR" ]; then
      export XDG_RUNTIME_DIR="/run/user/$(id -u)"
    fi
  '';

  # Port 22 is open on the LAN (nixos-fw). Keys only; root uses sudo or the console.
  services.openssh.settings = {
    PermitRootLogin = "no";
    PasswordAuthentication = false;
    KbdInteractiveAuthentication = false;
  };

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

  zramSwap = {
    memoryPercent = 200; # 200% of 4 GiB ≈ 8 GiB virtual; actual RAM bounded by zstd compression (~3-4x)
    memoryMax = 10 * 1024 * 1024 * 1024;
  };

  # stateVersion, experimental-features (the base two), auto-optimise-store, and
  # the nix.gc schedule come from ../../common/nixos.nix.
  #
  # The daemon only substitutes deploys and runs GC here (CI builds the system),
  # so it yields CPU and disk to the services. It does not bound its memory:
  # psi-oom freezes it during a stall instead.
  nix.daemonCPUSchedPolicy = "idle";
  nix.daemonIOSchedClass = "idle";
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
    # GC on free space, not only on the calendar: when the root disk drops below
    # 30 GiB during a build or substitution, the daemon collects dead paths until
    # 50 GiB are free. A nixpkgs bump unpacks ~22 GiB at once; with 24 GiB left
    # the cachix-agent's nix-store -r died mid-way, deploy after deploy.
    # Live generations are GC roots, so this frees only dead paths; the daily
    # nix.gc below drops the old generations themselves.
    # Both only act once a generation carrying them is active: if a deploy
    # already lacks space to restore its closure, free it by hand on the Pi
    # (`sudo nix-collect-garbage --delete-older-than 3d`, check `df -h /`), then
    # rerun the deploy-rpi5 workflow with force=true.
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

  # Three days, not BeAsT's month: the 171 GB root disk here also holds every
  # custom flake's build closure (keep-outputs/keep-derivations above), so old
  # generations are the first thing that has to go. A 7-day window (2026-11-26)
  # kept 41 generations: five 2 GiB copies of reactive-resume 6.1.0, three of
  # karakeep, and only 18 GB free, under min-free, so every deploy ran two
  # auto-GCs (~5 min) that freed nothing. Deploys land every 30 min, so three
  # days still leaves plenty of rollback points.
  # Daily, not weekly: the Pi deploys several times a day, so a weekly run with a
  # 7-day window kept up to 14 days (~110) of generations alive.
  nix.gc.options = "--delete-older-than 3d";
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
