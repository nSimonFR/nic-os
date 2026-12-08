# Papra — document-management app (papra-hq/papra). Replaced Paperless-ngx as
# the sole document archive (bills, invoices).
#
# Papra ships as a native package + NixOS module in nixpkgs-UNSTABLE only
# (`services.papra`), so we import that module from the unstable input and pin
# the package to `unstablePkgs.papra`. The aarch64 build is cached on
# cache.nixos.org — no source compile on the Pi.
#
# Unlike every other DB-backed service here, Papra is SQLite/libSQL ONLY (no
# Postgres). So:
#   * the metadata DB lives on the SSD at /var/lib/papra/db.sqlite (StateDirectory)
#     and is backed up via a nightly sqlite `.backup` timer in backups.nix
#     (lands on /mnt/data → restic → Storj), exactly like hass / vaultwarden.
#   * document files live on the HDD at /mnt/data/papra/documents so restic backs
#     them up directly (restic only covers /mnt/data — see storj-backup.nix).
#
# Idle-sleep: a single papra.service (PROCESS_MODE=all → web+worker+scheduler+
# ingestion in one process) sits behind systemd-socket-proxyd (socket-activate.nix),
# waking on first request and stopping after 10 min idle. Tradeoff: scheduled
# tasks / ingestion pause while asleep and resume on wake; Better Auth sessions
# are SQLite-backed so a cold wake is safe.
{
  config,
  lib,
  pkgs,
  tailnetFqdn,
  pgHost,
  pgPort,
  apertureUrl,
  ...
}:
let
  # Tailscale Serve (HTTPS :3450) → socket-activate proxy (:8220) → papra (:8221).
  externalPort = 3450;
  proxyPort = 8220;
  backendPort = 8221;

  appUrl = "https://${tailnetFqdn}:${toString externalPort}";

  documentsDir = "/mnt/data/papra/documents";
  ingestionDir = "/mnt/data/papra/ingestion";

  # Personal org ("Nico's organization") — auto-ingest target for the feeders.
  personalOrg = "org_g9brest62431f0c6w3uywbdr";
  # Top-level Nextcloud "PAPRA" folder (drive drop-zone; also the Proton poller's
  # ingestion target). Matches the user's ALL-CAPS top-level folder convention.
  ncUser = "nsimon";
  ncInbox = "/mnt/data/nextcloud/data/${ncUser}/files/PAPRA";

  # Read-only mirror organised <Type>/<Year>/ (papra-nc-sync). Deliberately
  # outside the Nextcloud user dir: that is bind-mounted to /mnt/data/cloud and
  # shared by Tailscale Drive as root, so anything in it is writable regardless
  # of mode. Nextcloud sees it through a files_external mount instead — it does
  # not traverse symlinks (PHOTOS -> immich has 0 oc_filecache rows).
  archiveDir = "/mnt/data/papra-archive";
  # Not "Papra": macOS File Provider folds case, so it clashed with PAPRA above.
  archiveMount = "PAPRA ARCHIVE";

  occ = "${config.services.nextcloud.occ}/bin/nextcloud-occ";

  # AUTH_PROVIDERS_CUSTOMS carries the client secret, so it is written by root
  # into a runtime env file; nothing is written while the secret is missing.
  ssoEnvFile = "/run/papra-sso/env"; # RuntimeDirectory below
  ssoProvider = {
    providerId = "pocket-id";
    providerName = "Pocket ID";
    clientId = "papra";
    discoveryUrl = "${config.nic.sso.issuer}/.well-known/openid-configuration";
    type = "oidc";
    scopes = [
      "openid"
      "profile"
      "email"
    ];
    pkce = true;
  };
  papraSsoEnv = pkgs.writeShellApplication {
    name = "papra-sso-env";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      umask 077
      : > ${ssoEnvFile}
      [ -r ${config.nic.sso.clients.papra.secretFile} ] || exit 0
      json=$(jq -c --rawfile s ${config.nic.sso.clients.papra.secretFile} \
        '[. + {clientSecret: ($s | rtrimstr("\n"))}]' ${pkgs.writeText "papra-sso.json" (builtins.toJSON ssoProvider)})
      printf "AUTH_PROVIDERS_CUSTOMS='%s'\n" "$json" > ${ssoEnvFile}
    '';
  };

  archiveMountScript = pkgs.writeShellApplication {
    name = "papra-nc-archive-mount";
    runtimeInputs = [ pkgs.jq ];
    text = builtins.readFile ../scripts/papra-nc-archive-mount.sh;
  };
in
{
  services.papra = {
    enable = true;
    # pkgs.papra resolves to unstablePkgs.papra via the overlay (overlays.nix) —
    # needs 26.6.0+ for AI auto-tagging.
    package = pkgs.papra;

    # AUTH_SECRET (Better Auth) + OPENAI_API_KEY (tiny-llm-gate) come from agenix.
    environmentFile = "/run/agenix/papra-env";

    environment = {
      # ── Networking / reverse-proxy ───────────────────────────────────────
      PORT = backendPort;
      SERVER_HOSTNAME = "127.0.0.1";
      # Better Auth is strict about origins behind a reverse proxy. All four must
      # carry the public Tailscale Serve URL or login/cookies break.
      APP_BASE_URL = appUrl;
      SERVER_BASE_URL = appUrl;
      CLIENT_BASE_URL = appUrl;
      TRUSTED_ORIGINS = appUrl;

      # ── Storage ──────────────────────────────────────────────────────────
      # DB stays on the SSD default (/var/lib/papra/db.sqlite); documents go to
      # the HDD so restic picks them up.
      DOCUMENT_STORAGE_FILESYSTEM_ROOT = documentsDir;

      # ── Ingestion drop-zone (migration path from Paperless) ──────────────
      # Files copied into <ingestionDir>/<organizationId>/ are ingested then
      # deleted (POST_PROCESSING default = delete). Polling watcher: robust for
      # bulk cp/rsync onto the HDD.
      INGESTION_FOLDER_IS_ENABLED = true;
      INGESTION_FOLDER_ROOT_PATH = ingestionDir;
      INGESTION_FOLDER_WATCHER_USE_POLLING = true;

      # ── OCR / content extraction ─────────────────────────────────────────
      # French + English. Papra takes a COMMA-separated picklist (eng,fra,deu),
      # not Paperless's "eng+fra" tesseract syntax — the config schema splits on
      # "," and validates each code against OCR_LANGUAGES.
      DOCUMENTS_OCR_LANGUAGES = "eng,fra";

      # ── AI auto-tagging: Papra-native, routed on-prem to beast ────────────
      # Papra's built-in auto-tagger runs on ingest, via the Aperture gate
      # (ai.gate-mintaka.ts.net → tiny-llm-gate on :4001, all on the tailnet, so
      # AI traffic shows up in Aperture's observability). The model is the
      # beast-only qwen3-vl:8b entry (NO cloud fallback in the gate), so OCR'd
      # content never leaves the network — a beast-down request errors rather
      # than routing to a cloud model. qwen3-vl:8b respects the strict
      # json_schema Papra's tagger requires and tags well in French.
      # Chat-only (no embeddings), so Aperture — which rejects /v1/embeddings —
      # handles every call; that's why this can route through Aperture while
      # karakeep (embedding-using) must hit :4001 directly.
      # NOTE: native tagging is fire-once with no retry — a doc ingested while
      # beast is asleep/down stays untagged until re-ingested (no wait-for-beast).
      AI_IS_ENABLED = true;
      OPENAI_BASE_URL = "${apertureUrl}/v1";
      AI_DEFAULT_MODEL = "openai://qwen3-vl:8b";
      AUTO_TAGGING_ENABLED = true;

      # First registered user becomes admin (module/app default).
      AUTH_FIRST_USER_AS_ADMIN = true;
      # Accounts exist; also stops Pocket ID sign-ins from creating new users.
      AUTH_IS_REGISTRATION_ENABLED = false;
    };
  };

  # Augment the upstream unit with nic-os specifics.
  # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix); email login stays.
  # Better Auth links by email only when the local user is verified: the
  # existing account needs users.email_verified = 1 (one-off DB fix, not here).
  systemd.services.papra = {
    after = [ "pocket-id-clients.service" ];
    wants = [ "pocket-id-clients.service" ];
    serviceConfig = {
      RuntimeDirectory = "papra-sso";
      RuntimeDirectoryMode = "0700";
      ExecStartPre = [ "+${lib.getExe papraSsoEnv}" ];
      EnvironmentFile = [ "-${ssoEnvFile}" ];
      # libSQL KV / tasks stores can write sqlite files relative to CWD; pin CWD
      # to the writable StateDirectory so they don't try to write under `/`.
      WorkingDirectory = "/var/lib/papra";
      # RPi5 boots without user-namespace support; make sure no hardening preset
      # leaves PrivateUsers=true on this unit (memory: "PrivateUsers RPi5").
      PrivateUsers = lib.mkForce false;
    };
    # Re-exec when the secret rotates.
    restartTriggers = [ config.age.secrets.papra-env.file ];
  };

  # HDD dirs owned by the papra service user (mirrors paperless consume-dir).
  # tmpfiles is a no-op if the paths already exist.
  systemd.tmpfiles.settings."10-papra" = {
    # mkForce: nixpkgs gained its own papra module in the 2026-09-19 unstable
    # bump and declares these same paths (documents 0700, ingestion 0770). Two
    # definitions of `.d.mode` fail eval, which blocks the whole rpi5 rebuild,
    # not just papra. Forced to the modes this host already runs — taking
    # upstream's stricter ones is fine (papra owns the dirs; the inbox feeder and
    # restic run as root, papra-backup as papra) but is its own change.
    "/mnt/data/papra".d = {
      user = "papra";
      group = "papra";
      mode = lib.mkForce "0755";
    };
    "${documentsDir}".d = {
      user = "papra";
      group = "papra";
      mode = lib.mkForce "0755";
    };
    "${ingestionDir}".d = {
      user = "papra";
      group = "papra";
      mode = lib.mkForce "0755";
    };
    # This mode IS the read-only guarantee: php-fpm runs as `nextcloud`, and
    # neither it nor nsimon is in group papra.
    "${archiveDir}".d = {
      user = "papra";
      group = "papra";
      mode = "0755";
    };
  };

  # ── Nextcloud "PAPRA" inbox feeder ────────────────────────────────────────
  # Files dropped into the Nextcloud PAPRA folder are copied into Papra's
  # ingestion drop-zone; Papra ingests them and its native auto-tagger tags them.
  # Originals are left in place (see script header). Runs as root to bridge the
  # nextcloud-owned source files → papra-owned ingestion dir.
  systemd.services.papra-inbox-watch = {
    description = "Feed the Nextcloud PAPRA folder into Papra ingestion";
    path = with pkgs; [
      coreutils
      findutils
      gnugrep
    ];
    environment = {
      PAPRA_INBOXES = ncInbox;
      PAPRA_INBOX_DEST = "${ingestionDir}/${personalOrg}";
    };
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      ExecStart = "${pkgs.bash}/bin/bash ${../scripts/papra-inbox-watch.sh}";
      StateDirectory = "papra-inbox-watch";
    };
  };
  systemd.timers.papra-inbox-watch = {
    description = "Poll the Nextcloud PAPRA folder";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "2min";
      Persistent = true;
    };
  };

  # ── Tagging safety-net: reconcile any UNTAGGED docs (waits for beast) ─────
  # Papra's native auto-tagger is fire-once with no retry, so a doc ingested
  # while beast was asleep/down stays untagged. This sweeps untagged docs on-prem
  # (beast-only qwen3-vl:8b) every 15 min; it aborts + retries next run when beast
  # is unreachable, so the backlog is tagged once beast returns. Runs as papra.
  systemd.services.papra-tag-sweep = {
    description = "Papra tagging safety-net (reconcile untagged docs)";
    serviceConfig = {
      Type = "oneshot";
      User = "papra";
      Group = "papra";
      WorkingDirectory = "/var/lib/papra";
      StateDirectory = "papra-tag-sweep";
      ExecStart = "${pkgs.nicos-scripts}/bin/papra-tag-sweep";
      # EX_TEMPFAIL = beast is off, its normal state — not a unit failure.
      SuccessExitStatus = [ 75 ];
    };
    environment.STATE_DIR = "/var/lib/papra-tag-sweep";
  };
  systemd.timers.papra-tag-sweep = {
    description = "Periodic Papra untagged-doc reconcile";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "6min";
      OnUnitActiveSec = "15min";
      Persistent = true;
    };
  };

  # ── Proton Mail feeder (via the existing hydroxide bridge) ────────────────
  # Polls the Proton "Papra" folder over hydroxide IMAP (:1143) and drops
  # document attachments (PDF/images, skips .ics) into Papra's ingestion
  # drop-zone. Processed messages tracked by Message-ID (mailbox never mutated).
  # Runs as root: reads the hydroxide-group bridge password + writes the
  # papra-owned ingestion dir. File a bill into the Proton "Papra" folder and it
  # lands in Papra within half an hour.
  systemd.services.papra-proton-poll = {
    description = "Feed Proton 'Papra' folder attachments into Papra ingestion";
    after = [
      "hydroxide.service"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    # Skipped while memory stalls (PSI full > 10 % over 1 min).
    unitConfig.ConditionMemoryPressure = "10%/1min";
    environment.PAPRA_PROTON_DEST = "${ingestionDir}/${personalOrg}";
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      ExecStart = "${pkgs.nicos-scripts}/bin/papra-proton-poll";
      StateDirectory = "papra-proton-poll";
    };
  };
  systemd.timers.papra-proton-poll = {
    description = "Poll Proton 'Papra' folder";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "4min";
      # Each run peaks at ~277 MiB and keeps hydroxide awake; bills can wait.
      OnUnitActiveSec = "30min";
      Persistent = true;
    };
  };

  # ── Papra → Nextcloud read-only archive ───────────────────────────────────
  # files_external ships disabled; it is in nextcloud.nix's appsToKeep, or
  # nextcloud-disable-defaults would drop this mount on the next activation.
  systemd.services.papra-nc-archive-mount = {
    description = "Mount the Papra archive into Nextcloud, read-only";
    wantedBy = [ "multi-user.target" ];
    after = [
      "nextcloud-setup.service"
      "systemd-tmpfiles-setup.service"
    ];
    requires = [ "nextcloud-setup.service" ];
    environment = {
      OCC = occ;
      ARCHIVE_DIR = archiveDir;
      ARCHIVE_MOUNT = archiveMount;
      NC_USER = ncUser;
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "root";
      ExecStart = lib.getExe archiveMountScript;
    };
  };

  # Reconciler, not a webhook: papra-tag-sweep writes documents_tags straight
  # into SQLite, so Papra's `document:tag:added` never fired and the old
  # receiver tagged 0 files in its lifetime. Root: reads Papra's DB and blobs,
  # writes the papra-owned archive, runs occ, reads Nextcloud's config.php.
  systemd.services.papra-nc-sync = {
    description = "Reconcile Papra documents into the read-only Nextcloud archive";
    after = [
      "postgresql.service"
      "papra-nc-archive-mount.service"
    ];
    wants = [ "papra-nc-archive-mount.service" ];
    environment = {
      PAPRA_DB = "/var/lib/papra/db.sqlite";
      PAPRA_DOCUMENTS_ROOT = documentsDir;
      PAPRA_ARCHIVE_ROOT = archiveDir;
      PAPRA_ARCHIVE_MOUNT = archiveMount;
      PAPRA_STATE_DIR = "/var/lib/papra-nc-sync";
      PAPRA_NC_SYNC_APPLY = "1";
      PAPRA_NC_SYNC_RULES_FILE = config.age.secrets.papra-archive-rules.path;
      NC_OCC = occ;
      NC_PG_HOST = pgHost;
      NC_PG_PORT = toString pgPort;
      NC_PG_DB = "nextcloud_production";
      NC_PG_USER = "nextcloud_user";
      NC_CONFIG = "/mnt/data/nextcloud/config/config.php";
      NC_USER = ncUser;
    };
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      StateDirectory = "papra-nc-sync";
      ExecStart = "${pkgs.nicos-scripts}/bin/papra-nc-sync";
    };
  };
  systemd.timers.papra-nc-sync = {
    description = "Periodic Papra -> Nextcloud archive reconcile";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Offset from papra-tag-sweep (6min/15min), so a fresh tag lands next pass.
      OnBootSec = "9min";
      OnUnitActiveSec = "15min";
      Persistent = true;
    };
  };

  nic.sso.clients.papra = {
    name = "Papra";
    callbackUrls = [ "${appUrl}/api/auth/oauth2/callback/pocket-id" ];
    launchUrl = appUrl;
    secretGroup = "root"; # read by the root ExecStartPre
    pkce = true;
  };

  # ── Socket-activated idle sleep (hosts/rpi5/lib/socket-activate.nix) ────────────
  # Proxy on :8220 lazily starts papra.service on first connection (Tailscale
  # Serve :3450 → here) and stops it after idleSec. readyProbe gates on
  # /api/ping (always-200 public route) because the Node server binds a little
  # after systemd "active" and ExecStartPre runs migrations on cold start.
  services.socketActivate.papra = {
    enable = true;
    realUnit = "papra.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString backendPort}";
    idleSec = 600;
    readyProbe = {
      url = "http://127.0.0.1:${toString backendPort}/api/ping";
      expectStatus = 200;
      timeoutSec = 120;
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  # Two mechanisms: the libSQL metadata DB is dumped by papra-backup, the
  # document files already sit on the HDD under /mnt/data/papra/documents.
  nic.services.papra = {
    backup = [
      "unit"
      "mnt-data"
    ];
    backupUnits = [ "papra-backup.service" ]; # backups.nix
    appUnits = [ "papra.service" ];

    public = {
      order = 80;
      port = 3450;
      backend = "http://127.0.0.1:8220";
      tile = {
        name = "Papra";
        icon = "papra.svg";
        group = "Docs & media";
        description = "Document archive (bills, invoices)";
        # Reads Papra's SQLite directly (:8087/papra), not Papra's HTTP API, so the
        # daily poll never wakes the socket-activated service.
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/papra";
          refreshInterval = 3600000;
          mappings = [
            {
              field = "documents";
              label = "Documents";
              format = "number";
            }
            {
              field = "tags";
              label = "Tags";
              format = "number";
            }
            {
              field = "size";
              label = "Storage";
              format = "bytes";
            }
          ];
        };
      };
    };
  };
}
