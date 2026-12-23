# Proactive reclaim (Meta TMO / Senpai): push cold memory of idle units into
# zram before global reclaim stalls everyone (nicos_scripts/monitoring/mem_reclaim.py).
# psi-oom stays the last resort; this stands aside while it may be acting.
# 2026-12-02: psi-oom took 369 actions in a day (Home Assistant killed 9 times).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nic.memReclaim;
in
{
  options.nic.memReclaim = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run the proactive memory.reclaim controller (rollback: false).";
    };
    dryRun = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Log what would be reclaimed, never write memory.reclaim.";
    };
    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Unit names or globs never reclaimed (latency-critical). Modules append.";
    };
    gentle = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Units reclaimed at a quarter of the ratio (interactive agents).";
    };
  };

  config = lib.mkIf cfg.enable {
    nic.memReclaim.exclude = [
      # every request waits on these
      "blocky.service"
      "tailscaled.service"
      "postgresql.service"
      "nginx.service"
      "vaultwarden.service"
      "home-assistant.service" # a ring is answered within seconds
      "sshd.service"
      "systemd-journald.service"
      # the memory guards themselves, and nix-daemon (psi-oom freezes it)
      "psi-oom.service"
      "mem-reclaim.service"
      "nix-daemon.service"
    ];
    nic.memReclaim.gentle = [
      "t3code.service"
      "hermes.service"
    ];

    systemd.services.mem-reclaim = {
      description = "Proactive memory.reclaim of idle units, backing off on their own memory pressure";
      wantedBy = [ "multi-user.target" ];
      after = [ "psi-oom.service" ];
      unitConfig.ConditionPathExists = "/sys/fs/cgroup/system.slice/memory.reclaim";
      environment = {
        MEM_RECLAIM_DRY_RUN = if cfg.dryRun then "1" else "0";
        MEM_RECLAIM_EXCLUDE = lib.concatStringsSep " " (lib.unique cfg.exclude);
        MEM_RECLAIM_GENTLE = lib.concatStringsSep " " (lib.unique cfg.gentle);
        # Conservative start: at zero pressure a unit gives up 0.05 % of
        # memory.current per 6 s pass (~26 % per idle hour), and nothing once
        # its own `some` stall reaches 0.1 % of the pass.
        MEM_RECLAIM_INTERVAL_SEC = "6";
        MEM_RECLAIM_RATIO = "0.0005";
        MEM_RECLAIM_PSI_THRESHOLD = "0.1";
        MEM_RECLAIM_MAX_STEP_MIB = "16";
        MEM_RECLAIM_PASS_MIB = "64";
        MEM_RECLAIM_MIN_MIB = "32";
        MEM_RECLAIM_WARMUP_SEC = "300";
        # psi-oom fires at full 2 s / 5 s (40 %): stop well before.
        MEM_RECLAIM_GLOBAL_FULL_MAX = "30";
        MEM_RECLAIM_SWAP_FREE_MIN_PCT = "10";
        MEM_RECLAIM_HOLD_SEC = "60";
      };
      serviceConfig = {
        ExecStart = lib.getExe (
          pkgs.nicos-scripts.slim {
            name = "mem-reclaim";
            module = "monitoring.mem_reclaim";
            files = [
              "monitoring/__init__.py"
              "monitoring/mem_reclaim.py"
            ];
          }
        );
        Restart = "always";
        RestartSec = 10;
        OOMScoreAdjust = -900;
        # The reclaim work runs in this process's context: keep it behind the services.
        Nice = 10;
        LimitMEMLOCK = "infinity";
        # DAC_OVERRIDE: memory.reclaim under user@1001 is owned by nsimon, mode 0200.
        CapabilityBoundingSet = [
          "CAP_DAC_OVERRIDE"
          "CAP_IPC_LOCK"
        ];
        AmbientCapabilities = [ ];
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
        # Not ProtectControlGroups / ProtectKernelTunables: they make /sys/fs/cgroup read-only.
      };
    };
  };
}
