# Off-site backup: restic pushes /mnt/data to Storj, and nothing else. A service's state gets
# there by living on the HDD (`mnt-data`) or through a nightly dump under /mnt/data/backups
# (`postgres` / `unit`), see lib/service-registration.nix.
#
# It must not run while dumps are being written (truncated or day-old files): the timer is at
# 04:30, after the last one, and the unit is `After=` every dump unit. Not `Wants=`: a failed
# dump must not stop the upload of the others; `backup-freshness` below reports it.
{
  config,
  lib,
  pkgs,
  telegramChatId,
  ...
}:
let
  restic = config.services.restic.backups.storj-daily;
  remote = lib.removePrefix "rclone:" restic.repository;

  telegramAlert = (import ../../../shared/notify.nix { inherit pkgs; }).alert {
    tokenFile = config.age.secrets.telegram-bot-token.path;
    chatId = telegramChatId;
    name = "telegram-alert-storj";
  };

  # Same repo/credentials/cache as the backup unit, minus PATH and unset vars.
  resticEnv = lib.filterAttrs (
    n: v: v != null && n != "PATH"
  ) config.systemd.services.restic-backups-storj-daily.environment;

  resticLimits = {
    Nice = 10;
    IOSchedulingClass = "idle";
    CPUQuota = "50%";
    # psi-oom spares adj < 0. On 2026-11-13 it killed the backup's rclone
    # (397 MiB, the largest process at 04:41) and no snapshot was saved.
    OOMScoreAdjust = -500;
  };

  backupFreshness = pkgs.writeShellApplication {
    name = "backup-freshness";
    runtimeInputs = with pkgs; [
      coreutils
      findutils
      gnugrep
      jq
      rclone
    ];
    text = builtins.readFile ../scripts/backup-freshness.sh;
  };

  # Every unit that writes a dump under /mnt/data/backups, derived rather than
  # listed: the postgres ones from the databases each service registered, the
  # rest from `nic.services.*.backupUnits`. A new service with a dump unit is
  # ordered ahead of restic by registering, with nothing to remember here.
  dumpUnits =
    config.nic.backupUnits
    ++ map (db: "postgresqlBackup-${db}.service") config.services.postgresqlBackup.databases;
in
{
  services.restic.backups.storj-daily = {
    # rclone:<remote-name>:<bucket> — uses the existing "storj" remote
    repository = "rclone:storj:rpi5-mnt-data";
    passwordFile = "/run/agenix/restic-password";
    rcloneConfigFile = "/run/agenix/rclone-storj";

    # The repo exists. With this on, a refused download also ran `restic init`,
    # whose "config file already exists" buried the real error.
    initialize = false;

    paths = [ "/mnt/data" ];
    exclude = [
      "lost+found"
      "/mnt/data/nix-build" # nix's build-dir (configuration.nix): transient
      "/mnt/data/swapfile"
      # Scryfall catalogue + a Moxfield mirror, both re-fetchable; ~0.9 GB
      # rewritten nightly (showmycards.nix).
      "/mnt/data/showmycards"
      "/mnt/data/romm" # ROMs, not backed up on purpose (romm.nix)
    ];

    timerConfig = {
      # 04:30 local (Europe/Paris) — 15 min after karakeep, the last dump, and
      # comfortably before the Sunday 05:00 reboot (auto-reboot.nix).
      OnCalendar = "*-*-* 04:30:00";
      Persistent = true; # catch up if the RPi was off at 04:30
      # Jitter kept small for the same reason it shrank: the window between the
      # last dump and the reboot is 30 minutes wide, and there is no
      # thundering herd to spread out on a single host.
      RandomizedDelaySec = "10m";
    };

    # The project caps downloads (20 GB/month on 2026-11-12, set in the Storj
    # console; egress is $7/TB), and repacking downloads every pack it rewrites:
    # at the default 5% this re-downloaded ~300 MB a night and exhausted the old
    # 10 GB cap on 2026-11-11. `unlimited` only deletes packs that are
    # wholly unused, so pruning downloads nothing; the leftover garbage costs
    # cents of storage.
    pruneOpts = [
      "--keep-daily 7"
      "--keep-weekly 4"
      "--keep-monthly 6"
      "--max-unused unlimited"
    ];

    extraBackupArgs = [
      "--one-file-system" # don't cross bind mounts (e.g. SSD-backed immich dirs)
      "--pack-size 60" # 60 MiB packs — reduces Storj segment fees
      "--exclude-caches"
    ];
  };

  systemd.services.restic-backups-storj-daily = {
    after = dumpUnits;

    # Resource limits: RPi5 has 4 GiB RAM; prevent restic from competing
    # with HA, Immich, etc.
    serviceConfig = resticLimits;
  };

  # ── Verification ────────────────────────────────────────────────────────────
  # Both fail loudly; systemd-failed-alert (monitoring.nix) relays to Telegram.
  systemd.services.backup-freshness = {
    description = "Check every dump and the Storj snapshot are fresh";
    after = [ "restic-backups-storj-daily.service" ];
    environment = resticEnv // {
      STORJ_REMOTE = remote;
      STORJ_ALERT = telegramAlert;
      PG_DIR = config.services.postgresqlBackup.location;
      PG_DBS = toString config.services.postgresqlBackup.databases;
      DUMP_ROOT = "/mnt/data/backups";
      MAX_AGE_H = "26";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe backupFreshness;
    };
  };

  systemd.timers.backup-freshness = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 07:00:00";
      Persistent = true;
    };
  };

  # Reads back ~1 GiB of random packs a month. The weekly 5% (4.6 GB) was half
  # the 10 GB download cap; Storj already checks its own erasure-coded data.
  systemd.services.restic-check-storj = {
    description = "restic integrity check of the Storj repository";
    environment = resticEnv;
    serviceConfig = resticLimits // {
      Type = "oneshot";
      ExecStart = "${lib.getExe restic.package} check --read-data-subset=1G";
    };
  };

  systemd.timers.restic-check-storj = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-01 11:00:00";
      Persistent = true;
    };
  };
}
