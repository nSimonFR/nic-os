# backups.nix — daily database backups to /mnt/data/backups/
# Each backup lands on the HDD so restic (storj-backup.nix) picks it up.
{ pkgs, ... }:
{
  # `databases` is derived from `nic.services.<name>.postgresDatabases`
  # (lib/service-registration.nix).
  services.postgresqlBackup = {
    enable = true;
    location = "/mnt/data/backups/postgresql";
    # Uncompressed so restic can dedup night to night; it compresses on upload.
    compression = "none";
    startAt = "*-*-* 03:00:00";
  };

  # ── SQLite backups ─────────────────────────────────────────────────────
  systemd.tmpfiles.rules = [
    "d /mnt/data/backups/hass 0750 hass hass -"
    "d /mnt/data/backups/vaultwarden 0750 vaultwarden vaultwarden -"
    "d /mnt/data/backups/pocket-id 0750 pocket-id pocket-id -"
    "d /mnt/data/backups/gramps-web 0750 gramps-web gramps-web -"
    "d /mnt/data/backups/karakeep 0750 karakeep karakeep -"
    "d /mnt/data/backups/wealthfolio 0750 wealthfolio wealthfolio -"
    "d /mnt/data/backups/blogwatcher 0750 nsimon users -"
    "d /mnt/data/backups/mail-digest 0750 nsimon users -"
    "d /mnt/data/backups/hermes 0750 nsimon users -"
    "d /mnt/data/backups/romm 0750 romm romm -"
  ];

  # The recorder DB is only history; .storage/ (integrations, devices, entity
  # registry, auth, UI dashboards) and the YAML are what a restore needs.
  systemd.services.hass-backup = {
    description = "Home Assistant database + config backup";
    serviceConfig = {
      Type = "oneshot";
      User = "hass";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      OUT=/mnt/data/backups/hass
      ${pkgs.sqlite}/bin/sqlite3 /var/lib/hass/home-assistant_v2.db ".backup '$OUT/hass-$STAMP.db'"
      # Exit 1 = a file changed while read (HA rewrites .storage live); 2+ is fatal.
      rc=0
      ${pkgs.gnutar}/bin/tar -cf "$OUT/hass-config-$STAMP.tar" -C /var/lib/hass \
        --exclude='./home-assistant_v2.db*' --exclude=./backups --exclude=./deps \
        --exclude=./tts --exclude=./.cache . || rc=$?
      [ "$rc" -le 1 ]
      ${pkgs.findutils}/bin/find "$OUT" -name "hass-*" -mtime +7 -delete
    '';
  };

  systemd.timers.hass-backup = {
    description = "Daily Home Assistant backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:00:00";
      Persistent = true;
    };
  };

  # On the SSD, outside /mnt/data, so this dump is the portfolio's only way to Storj. `.backup`
  # because the server holds the DB open: a plain copy could catch a torn page.
  systemd.services.wealthfolio-backup = {
    description = "Wealthfolio database backup";
    serviceConfig = {
      Type = "oneshot";
      User = "wealthfolio";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      ${pkgs.sqlite}/bin/sqlite3 /var/lib/wealthfolio/wealthfolio.db ".backup '/mnt/data/backups/wealthfolio/wealthfolio-$STAMP.db'"
      ${pkgs.findutils}/bin/find /mnt/data/backups/wealthfolio -name "wealthfolio-*.db*" -mtime +7 -delete
    '';
  };

  systemd.timers.wealthfolio-backup = {
    description = "Daily Wealthfolio backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:15:00";
      Persistent = true;
    };
  };

  # Everything is under /var/lib/karakeep on the SSD, outside restic's /mnt/data. db.db holds the
  # bookmarks, assets/ the favicons and images. Runs as karakeep to read the 0600 DB.
  systemd.services.karakeep-backup = {
    description = "Karakeep database + assets backup";
    serviceConfig = {
      Type = "oneshot";
      User = "karakeep";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      OUT=/mnt/data/backups/karakeep
      ${pkgs.sqlite}/bin/sqlite3 /var/lib/karakeep/db.db ".backup '$OUT/karakeep-$STAMP.db'"
      ${pkgs.sqlite}/bin/sqlite3 /var/lib/karakeep/queue.db ".backup '$OUT/karakeep-queue-$STAMP.db'"
      ${pkgs.gnutar}/bin/tar -cf "$OUT/karakeep-assets-$STAMP.tar" -C /var/lib/karakeep assets
      ${pkgs.findutils}/bin/find "$OUT" -type f -mtime +7 -delete
    '';
  };

  systemd.timers.karakeep-backup = {
    description = "Daily Karakeep backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:15:00";
      Persistent = true;
    };
  };

  # Registered here because blogwatcher has no module and Hermes' is a home-manager one, where
  # `nic.services` doesn't exist. Registering is what orders restic after these dumps.
  nic.services.blogwatcher = {
    backup = [ "unit" ];
    backupUnits = [ "blogwatcher-backup.service" ];
  };

  nic.services.hermes = {
    backup = [ "unit" ];
    backupUnits = [ "hermes-backup.service" ];
  };

  # Same reason as blogwatcher: the digest is a Hermes cron script, and Hermes'
  # module is home-manager, where `nic.services` does not exist.
  nic.services.mail-digest = {
    backup = [ "unit" ];
    backupUnits = [ "mail-digest-backup.service" ];
  };

  # Every mail Jev classified, with its signals and rank: re-classifying costs money and gives
  # other numbers. Runs as nsimon, whose home holds the DB; `.backup` is safe against the 08:30
  # digest.
  systemd.services.mail-digest-backup = {
    description = "mail-digest database backup";
    serviceConfig = {
      Type = "oneshot";
      User = "nsimon";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      ${pkgs.sqlite}/bin/sqlite3 /home/nsimon/.mail-digest/mail.db ".backup '/mnt/data/backups/mail-digest/mail-digest-$STAMP.db'"
      ${pkgs.findutils}/bin/find /mnt/data/backups/mail-digest -name "mail-digest-*.db*" -mtime +7 -delete
    '';
  };

  systemd.timers.mail-digest-backup = {
    description = "Daily mail-digest backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:30:00";
      Persistent = true;
    };
  };

  # Feeds and read/unread state live only in /home/nsimon/.blogwatcher/blogwatcher.db, on the
  # SSD. Runs as nsimon; `.backup` is safe against a concurrent `scan`.
  systemd.services.blogwatcher-backup = {
    description = "blogwatcher database backup";
    serviceConfig = {
      Type = "oneshot";
      User = "nsimon";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      ${pkgs.sqlite}/bin/sqlite3 /home/nsimon/.blogwatcher/blogwatcher.db ".backup '/mnt/data/backups/blogwatcher/blogwatcher-$STAMP.db'"
      ${pkgs.findutils}/bin/find /mnt/data/backups/blogwatcher -name "blogwatcher-*.db*" -mtime +7 -delete
    '';
  };

  # 04:20, ahead of restic's 04:30–04:40 window, so the dump is a day old at
  # most rather than a day stale. The `After=` ordering above is the guarantee;
  # this is the margin that keeps it from ever mattering.
  systemd.timers.blogwatcher-backup = {
    description = "Daily blogwatcher backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:20:00";
      Persistent = true;
    };
  };

  # Everything Hermes was told lives in /home/nsimon/.hermes, on the SSD. Dumped:
  #
  #   state.db                   conversations and sessions
  #   kanban.db                  task board
  #   memory_store.db            memory
  #   verification_evidence.db   verification trail
  #   cron/executions.db         job history
  #   memories/, memory/         MEMORY.md / USER.md, written at runtime
  #   cron/jobs.json             live jobs, edited by the agent: the repo has no copy
  #
  # Skipped: what a rebuild recreates (skills, documents, caches, .env), logs, and sessions/
  # (debug dumps). `.timeout 60000` because Hermes writes continuously.
  systemd.services.hermes-backup = {
    description = "Hermes agent state backup";
    serviceConfig = {
      Type = "oneshot";
      User = "nsimon";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      OUT=/mnt/data/backups/hermes
      H=/home/nsimon/.hermes
      for db in state kanban memory_store verification_evidence; do
        ${pkgs.sqlite}/bin/sqlite3 "$H/$db.db" ".timeout 60000" ".backup '$OUT/$db-$STAMP.db'"
      done
      ${pkgs.sqlite}/bin/sqlite3 "$H/cron/executions.db" ".timeout 60000" ".backup '$OUT/executions-$STAMP.db'"
      ${pkgs.gnutar}/bin/tar -cf "$OUT/files-$STAMP.tar" -C "$H" memories memory cron/jobs.json
      ${pkgs.findutils}/bin/find "$OUT" -type f -mtime +7 -delete
    '';
  };

  systemd.timers.hermes-backup = {
    description = "Daily Hermes backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:25:00";
      Persistent = true;
    };
  };

  # ── Vaultwarden (file copy from built-in hot backup) ───────────────────
  systemd.services.vaultwarden-backup = {
    description = "Vaultwarden off-site backup";
    serviceConfig = {
      Type = "oneshot";
      User = "vaultwarden";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      ${pkgs.coreutils}/bin/cp /var/backup/vaultwarden/db.sqlite3 "/mnt/data/backups/vaultwarden/vaultwarden-$STAMP.db"
      ${pkgs.coreutils}/bin/cp /var/backup/vaultwarden/rsa_key.pem /mnt/data/backups/vaultwarden/
      ${pkgs.findutils}/bin/find /mnt/data/backups/vaultwarden -name "vaultwarden-*.db*" -mtime +7 -delete
    '';
  };

  systemd.timers.vaultwarden-backup = {
    description = "Daily Vaultwarden backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:15:00";
      Persistent = true;
    };
  };

  # ── Pocket ID (users, passkeys, OIDC clients) ──────────────────────────
  # ENCRYPTION_KEY lives in agenix; client secrets are re-registered from
  # /var/lib/pocket-id-clients by pocket-id-clients.
  systemd.services.pocket-id-backup = {
    description = "Pocket ID SQLite backup";
    serviceConfig = {
      Type = "oneshot";
      User = "pocket-id";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      OUT=/mnt/data/backups/pocket-id
      ${pkgs.sqlite}/bin/sqlite3 /var/lib/pocket-id/data/pocket-id.db ".backup '$OUT/pocket-id-$STAMP.db'"
      ${pkgs.findutils}/bin/find "$OUT" -name "pocket-id-*.db" -mtime +7 -delete
    '';
  };

  systemd.timers.pocket-id-backup = {
    description = "Daily Pocket ID backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:25:00";
      Persistent = true;
    };
  };

  # ── Gramps Web (per-tree SQLite + media) ───────────────────────────────
  systemd.services.gramps-web-backup = {
    description = "Gramps Web family trees + media backup";
    serviceConfig = {
      Type = "oneshot";
      User = "gramps-web";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      OUT=/mnt/data/backups/gramps-web
      ${pkgs.sqlite}/bin/sqlite3 /var/lib/gramps-web/data/users.sqlite ".backup '$OUT/users-$STAMP.sqlite'"
      for tree in /var/lib/gramps-web/data/grampsdb/*/; do
        id=$(${pkgs.coreutils}/bin/basename "$tree")
        ${pkgs.sqlite}/bin/sqlite3 "$tree/sqlite.db" ".backup '$OUT/tree-$id-$STAMP.db'"
      done
      ${pkgs.gnutar}/bin/tar -cf "$OUT/media-$STAMP.tar" -C /var/lib/gramps-web media
      ${pkgs.findutils}/bin/find "$OUT" -mtime +7 -delete
    '';
  };

  systemd.timers.gramps-web-backup = {
    description = "Daily Gramps Web backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:45:00";
      Persistent = true;
    };
  };
}
