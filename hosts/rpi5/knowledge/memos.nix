# hosts/rpi5/knowledge/memos.nix
#
# Memos — self-hosted timeline of short notes (usememos/memos): the work
# journal's feed. Collectors and agents write to it over REST / MCP (`/mcp`),
# screenshots arrive as attachments, entries carry a location for the Map page.
#
# nixpkgs module; package from unstable because release-26.05 ships 0.25.3,
# older than MCP (0.27) and the Calendar/Map pages (0.31). Always-on, no socket
# activation: a Go binary at tens of MB, and MCP clients would pin it awake.
{
  config,
  lib,
  pkgs,
  unstablePkgs,
  tinyLlmGateUrl,
  telegramChatId,
  username,
  ...
}:
let
  internalPort = 13356;
  dataDir = "/var/lib/memos";
  # Attachments land in $MEMOS_DATA/assets (upstream default template); bound
  # from the HDD so restic covers them without a dump step.
  assetsDir = "/mnt/data/memos/assets";
  # Memos loads memos-idp-*.json from /etc/secrets at startup and refuses to
  # start on an invalid one, so the file is written only when the issuer's
  # discovery answers; otherwise Memos starts password-only.
  ssoDir = "/run/memos-sso"; # RuntimeDirectory, bound read-only to /etc/secrets
  ssoProvider = {
    uid = "pocket-id";
    name = "Pocket ID";
    type = "OAUTH2";
    config.oauth2Config = {
      clientId = "memos";
      scopes = [
        "openid"
        "profile"
        "email"
      ];
      fieldMapping = {
        identifier = "sub";
        displayName = "name";
        email = "email";
      };
    };
  };
  memosSsoIdp = pkgs.writeShellApplication {
    name = "memos-sso-idp";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
      pkgs.coreutils
    ];
    text = ''
      umask 077
      out=${ssoDir}/memos-idp-pocket-id.json
      rm -f "$out"
      [ -r ${config.nic.sso.clients.memos.secretFile} ] || exit 0
      # Retry: a start before Pocket ID answers (boot, deploy) left Memos password-only.
      disco=$(curl -fsS --max-time 5 --retry 6 --retry-delay 5 --retry-all-errors ${config.nic.sso.issuer}/.well-known/openid-configuration) || exit 0
      jq --rawfile s ${config.nic.sso.clients.memos.secretFile} --argjson d "$disco" '
        .config.oauth2Config += {
          clientSecret: ($s | rtrimstr("\n")),
          authUrl: $d.authorization_endpoint,
          tokenUrl: $d.token_endpoint,
          userInfoUrl: $d.userinfo_endpoint
        }
        | if [.config.oauth2Config[]] | all(. != null) then . else error("discovery incomplete") end
      ' ${pkgs.writeText "memos-idp.json" (builtins.toJSON ssoProvider)} > "$out.tmp" || { rm -f "$out.tmp"; exit 0; }
      chown memos:memos "$out.tmp"
      mv "$out.tmp" "$out"
    '';
  };
  redoDir = "/var/lib/journal-daily-redo";
  redoFile = "${redoDir}/days";
  telegramSend = (import ../../../shared/notify.nix { inherit pkgs; }).send {
    tokenFile = config.age.secrets.telegram-bot-token.path;
    chatId = telegramChatId;
    name = "journal-daily-telegram-send";
  };
  journalService = { description, extraEnv }: {
    inherit description;
    after = [
      "memos.service"
      "postgresql.service"
      "freereps-to-dawarich.service"
    ];
    wants = [ "memos.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.nicos-scripts}/bin/journal-daily";
      StateDirectory = "journal-daily";
      Environment = [
        "JOURNAL_STATE=/var/lib/journal-daily/days.json"
        "JOURNAL_DRY_RUN=0"
        "MEMOS_URL=http://127.0.0.1:${toString internalPort}"
        "MEMOS_TOKEN_FILE=${config.age.secrets.memos-token.path}"
        "SURE_API_KEY_FILE=${config.age.secrets.sure-journal-api-key.path}"
        "SURE_PUBLIC_URL=${config.nic.services.sure.public.publicUrl}"
        "PSQL_BIN=${config.services.postgresql.package}/bin/psql"
        "RUNUSER_BIN=${pkgs.util-linux}/bin/runuser"
        "GIT_BIN=${pkgs.git}/bin/git"
        # Side-project notes: `entire dispatch --local` as nsimon, one agent call per active day.
        "JOURNAL_DISPATCH_REPOS=/home/nsimon/nic-os"
        # Work notes: cloud `entire dispatch` of the day's repos owned by these.
        "JOURNAL_WORK_OWNERS_FILE=${config.age.secrets.journal-work-owners.path}"
        # The single "Nico's Family" tree (multi-tree mode keys it by id); I0009 = me.
        "GRAMPS_DB=/var/lib/gramps-web/data/grampsdb/6a51098a/sqlite.db"
        "GRAMPS_HOME_PERSON=I0009"
        "GRAMPS_URL=${config.services.gramps-web.baseUrl}"
        "JOURNAL_FONT=${pkgs.inter}/share/fonts/truetype/InterVariable.ttf"
        "AIRTRAIL_URL=${config.nic.services.airtrail.public.publicUrl}"
        "HA_DB=/var/lib/hass/home-assistant_v2.db"
        # Sure accounts for 💸 Dépenses; the joint one gets its own total.
        # Quoted: systemd splits an Environment= line on spaces.
        "\"JOURNAL_SPEND_ACCOUNTS=SG - Courant,Sumeria - Current,Swile\""
        "JOURNAL_JOINT_ACCOUNTS=Burgieland"
        # Dawarich's Immich key reads assets only; memories and the memory-create job need this one.
        "IMMICH_ADMIN_KEY_FILE=${config.age.secrets.immich-api-key.path}"
        # One-line summary on top, by gpt-6-luna (cloud, ChatGPT plan): it sees the
        # visible text only — no links, no collapsed blocks, no family history.
        "TINY_LLM_GATE_URL=${tinyLlmGateUrl}"
      ]
      ++ extraEnv;
      TimeoutStartSec = "45min";
    };
  };

in
{
  services.memos = {
    enable = true;
    package = unstablePkgs.memos;
    inherit dataDir;
    # Replaces the module default wholesale. MEMOS_MODE is gone upstream: the
    # SQLite file is memos_prod.db unless --demo.
    settings = {
      MEMOS_ADDR = "127.0.0.1";
      MEMOS_PORT = toString internalPort;
      MEMOS_DATA = dataDir;
      MEMOS_DRIVER = "sqlite";
      MEMOS_INSTANCE_URL = config.nic.services.memos.public.publicUrl;
    };
  };

  systemd.tmpfiles.rules = [
    "d ${redoDir} 0700 ${username} users -"
    "d /mnt/data/memos 0750 memos memos -"
    "d ${assetsDir} 0750 memos memos -"
    "d /mnt/data/backups/memos 0750 memos memos -"
  ];

  # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix); password login
  # stays. The existing account is linked once in Settings → Linked identities
  # after a password sign-in.
  systemd.services.memos = {
    after = [ "pocket-id-clients.service" ];
    wants = [ "pocket-id-clients.service" ];
    unitConfig.RequiresMountsFor = [ assetsDir ];
    serviceConfig = {
      BindPaths = [ "${assetsDir}:${dataDir}/assets" ];
      RuntimeDirectory = "memos-sso";
      RuntimeDirectoryMode = "0700";
      ExecStartPre = [ "+${lib.getExe memosSsoIdp}" ];
      BindReadOnlyPaths = [ "${ssoDir}:/etc/secrets" ];
      # The module sets RestartSec but no Restart; earlyoom's SIGTERM exits 0.
      Restart = "always";
    };
  };

  systemd.services.memos-backup = {
    description = "Memos database backup";
    # restic ships the dump at 04:30 (ordered after this unit). The 08:00
    # journal entry lands in the next night's dump; `after` covers a catch-up
    # run of both timers at boot.
    after = [ "journal-daily.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "memos";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      OUT=/mnt/data/backups/memos
      ${pkgs.sqlite}/bin/sqlite3 ${dataDir}/memos_prod.db ".timeout 60000" ".backup '$OUT/memos-$STAMP.db'"
      ${pkgs.findutils}/bin/find "$OUT" -name "memos-*.db*" -mtime +7 -delete
    '';
  };

  systemd.timers.memos-backup = {
    description = "Daily Memos backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:15:00";
      Persistent = true;
    };
  };

  # One journal entry per day (workouts + Immich photos). The day ends at 04:00; the
  # run waits until 08:00 for the phone's overnight uploads (evening photos, points,
  # plays) and sends the entry to Telegram at a readable hour. Root for `runuser -u postgres`.
  systemd.services.journal-daily = journalService {
    description = "Daily journal entries in Memos (workouts + photos)";
    # Yesterday's entry to Telegram, replacing Hermes' memories and Dawarich jobs.
    extraEnv = [
      "TELEGRAM_SEND=${telegramSend}"
      "MEMOS_PUBLIC_URL=${config.nic.services.memos.public.publicUrl}"
    ];
  };

  # Rewrites the days nsimon lists in redoFile (YYYY-MM-DD, one per line), then
  # `systemctl start journal-daily-redo`: agents may (agent-access.nix), and root
  # parses only dates from the file.
  systemd.services.journal-daily-redo = journalService {
    description = "Rewrite chosen days of the Memos journal";
    extraEnv = [ "JOURNAL_REDO_FILE=${redoFile}" ];
  };

  systemd.timers.journal-daily = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 08:00:00";
      Persistent = true;
    };
  };

  nic.sso.clients.memos = {
    name = "Memos";
    callbackUrls = [ "${config.nic.services.memos.public.publicUrl}/auth/callback" ];
    launchUrl = config.nic.services.memos.public.publicUrl;
    secretGroup = "root"; # read by the root ExecStartPre
    pkce = true;
  };

  nic.services.memos = {
    backup = [
      "unit"
      "mnt-data"
    ];
    backupUnits = [ "memos-backup.service" ];

    public = {
      order = 100; # row 3, journal: Calino, here, FreeReps, Ryot
      port = 4020;
      backend = "http://127.0.0.1:${toString internalPort}";
      authenticated = true;
      tile = {
        name = "Memos";
        icon = "memos.png";
        group = "Life";
        description = "Work journal";
        # homepage-stats reads journal-daily's state on each request; see fetch_memos.
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/memos";
          refreshInterval = 3600000;
          mappings = [
            {
              field = "days";
              label = "Days";
              format = "number";
            }
            {
              field = "agenda";
              label = "Agenda";
              format = "number";
            }
            {
              field = "activity";
              label = "Activity";
              format = "text";
            }
          ];
        };
      };
    };
  };
}
