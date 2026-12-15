# Paperless-ngx: the document archive (bills, payslips, tax, IDs). Replaced Papra
# on 2026-12; papra's data stays on disk until the import is checked.
#
# Run as a back end: documents come in through the Nextcloud inbox folder, Gmail
# mail rules, the Proton label poller and travel-cal-sync's mail filing; they go
# out through the read-only Nextcloud archive, the API and MCP. The web UI is
# for the occasional fix.
#
# 3.x is needed for the native AI features, and 26.11 ships 2.20: the package and
# its module both come from nixpkgs-unstable (the module carries the v3 secret-key
# and Tantivy-index handling the stable one lacks).
#
# Storage: Postgres DB on the SSD (dumped nightly); originals, archive PDFs and
# thumbnails on the HDD under /mnt/data/paperless (restic). dataDir on the SSD
# holds only rebuildable state: classifier, search index, beat schedule.
{
  config,
  lib,
  pkgs,
  unstablePkgs,
  inputs,
  tailnetFqdn,
  beastOllamaUrl,
  redisHost,
  redisPort,
  username,
  ...
}:
let
  # Tailscale Serve (HTTPS :3450) → socket-activate proxy (:8220) → granian (:8221).
  # Papra's ports, so existing links keep working.
  externalPort = 3450;
  proxyPort = 8220;
  backendPort = 8221;

  appUrl = "https://${tailnetFqdn}:${toString externalPort}";
  proxyUrl = "http://127.0.0.1:${toString proxyPort}";
  # Public and cheap: the readiness probe and the drain's keep-alive.
  loginUrl = "${proxyUrl}/accounts/login/";

  root = "/mnt/data/paperless";
  mediaDir = "${root}/media";
  consumeDir = "${root}/consume";
  originalsDir = "${mediaDir}/documents/originals";
  # Uploads and mail attachments wait here for the worker. Not /tmp: each unit
  # has its own PrivateTmp, and the stack's is wiped when it sleeps.
  scratchDir = "/var/lib/paperless/scratch";

  papraIngestion = "/mnt/data/papra/ingestion";

  ncUser = "nsimon";
  ncFiles = "/mnt/data/nextcloud/data/${ncUser}/files";
  # Two starred top-level Nextcloud folders: the read-only archive, and the
  # inbox that empties itself as Paperless files what is dropped in it.
  archiveMount = "ARCHIVE";
  inboxFolder = "INGEST";
  ncInbox = "${ncFiles}/${inboxFolder}";
  occ = "${config.services.nextcloud.occ}/bin/nextcloud-occ";

  adminUser = "nsimon";
  adminPasswordFile = config.age.secrets.paperless-admin-password.path;

  cfg = config.services.paperless;
  stackUnits = [
    "paperless-web"
    "paperless-task-queue"
    "paperless-consumer"
    "paperless-scheduler"
  ];

  # PAPERLESS_SOCIALACCOUNT_PROVIDERS carries the client secret, so root writes
  # it into a runtime env file; nothing is written while the secret is missing.
  ssoEnvFile = "/run/paperless-sso/env";
  ssoProviders = {
    openid_connect.APPS = [
      {
        provider_id = "pocket-id";
        name = "Pocket ID";
        client_id = "paperless";
        settings.server_url = "${config.nic.sso.issuer}/.well-known/openid-configuration";
      }
    ];
  };
  ssoEnv = pkgs.writeShellApplication {
    name = "paperless-sso-env";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      umask 077
      : > ${ssoEnvFile}
      [ -r ${config.nic.sso.clients.paperless.secretFile} ] || exit 0
      json=$(jq -c --rawfile s ${config.nic.sso.clients.paperless.secretFile} \
        '.openid_connect.APPS[0].secret = ($s | rtrimstr("\n"))' \
        ${pkgs.writeText "paperless-sso.json" (builtins.toJSON ssoProviders)})
      printf "PAPERLESS_SOCIALACCOUNT_PROVIDERS='%s'\n" "$json" > ${ssoEnvFile}
    '';
  };

  # Waits (in the socket backlog) for a cold start: migrations run first.
  wake = "${pkgs.curl}/bin/curl -s -o /dev/null --retry 5 --retry-all-errors --retry-delay 30 --max-time 900 ${loginUrl}";

  apiEnv = {
    PAPERLESS_URL = proxyUrl;
    PAPERLESS_USER = adminUser;
    PAPERLESS_PASSWORD_FILE = adminPasswordFile;
  };

  drain = pkgs.writeShellApplication {
    name = "paperless-drain";
    runtimeInputs = [
      cfg.manage
      config.services.postgresql.package
      pkgs.curl
      pkgs.coreutils
      pkgs.findutils
      pkgs.util-linux
    ];
    text = builtins.readFile ../scripts/paperless-drain.sh;
  };

  archiveMountScript = pkgs.writeShellApplication {
    name = "paperless-nc-archive-mount";
    runtimeInputs = [
      pkgs.jq
      pkgs.curl
      pkgs.coreutils
    ];
    text = builtins.readFile ../scripts/paperless-nc-archive-mount.sh;
  };

  # woob core from nixpkgs, its site modules from the woob-src input (master).
  # schwifty: a bank module imports it. No python-jose (nixpkgs marks it
  # insecure), so the modules that need it can't load. cryptography: the
  # Vaultwarden org key (RSA) that opens the portal logins.
  # Site modules with local fixes (woob-patches/, see each patch's header).
  woobModules = "${
    pkgs.applyPatches {
      name = "woob-modules";
      src = inputs.woob-src;
      patches = [ ./woob-patches/franceconnect-impots-otp.patch ];
    }
  }/modules";

  woobPython = pkgs.python3.withPackages (ps: [
    ps.woob
    ps.schwifty
    ps.cryptography
  ]);

  # Root-only CLI: model bench, re-typing, quality audit (nicos_scripts/paperless/ai.py).
  aiState = "/var/lib/paperless-ai";
  paperlessAi = pkgs.writeShellApplication {
    name = "paperless-ai";
    text = ''
      set -a
      # shellcheck disable=SC1091
      . ${config.age.secrets.paperless-env.path}
      set +a
      export PAPERLESS_URL=${apiEnv.PAPERLESS_URL} PAPERLESS_USER=${apiEnv.PAPERLESS_USER}
      export PAPERLESS_PASSWORD_FILE=${apiEnv.PAPERLESS_PASSWORD_FILE}
      export PAPERLESS_AI_LLM_ENDPOINT=${cfg.settings.PAPERLESS_AI_LLM_ENDPOINT}
      export PAPERLESS_AI_LLM_MODEL=${cfg.settings.PAPERLESS_AI_LLM_MODEL}
      export PAPERLESS_AI_STATE=${aiState}
      ${wake}
      exec ${pkgs.nicos-scripts}/bin/paperless-ai "$@"
    '';
  };

  # The last run's log of a portal fetcher, for the T3 task on beast that
  # starts the unit (nsimon cannot read the system journal). Portal names and
  # errors only. `<name>.log`; woob's is last.log.
  reportDir = "/var/lib/paperless-woob-report";
  woobReport = "${reportDir}/last.log";
  writeReport =
    file:
    pkgs.writeShellScript "paperless-fetch-report" ''
      ${pkgs.systemd}/bin/journalctl _SYSTEMD_INVOCATION_ID="$INVOCATION_ID" -o short-iso --no-pager \
        > ${file}.tmp
      echo "result: $SERVICE_RESULT exit: $EXIT_STATUS" >> ${file}.tmp
      chown ${username} ${file}.tmp
      chmod 0600 ${file}.tmp
      mv ${file}.tmp ${file}
    '';

  # Ameli's monthly statements: its login rejects plain HTTP and headless
  # browsers (WAF), so woob can't log in. ameli-cli drives a real Chromium,
  # here on a virtual X display. See nicos_scripts/paperless/ameli_sync.py.
  ameli-cli = pkgs.python3Packages.buildPythonApplication {
    pname = "ameli-cli";
    version = "0.1.0-unstable-2026-10-01";
    pyproject = true;
    src = pkgs.fetchFromGitHub {
      owner = "cbenz";
      repo = "ameli-cli";
      # renovate: datasource=git-refs depName=https://github.com/cbenz/ameli-cli branch=main
      rev = "cb4afbcd6fdecebfd0932c228a2ffdbc7df464e0";
      hash = "sha256-yk7sLETWEMa6CvKyloGfDdJJLaZTfNuRH0H1MRGHyb4=";
    };
    # Pinned below the uv_build nixpkgs ships; the build is plain.
    postPatch = ''
      substituteInPlace pyproject.toml --replace-fail '"uv_build>=0.12.5,<0.13.0"' '"uv_build"'
    '';
    build-system = [ pkgs.python3Packages.uv-build ];
    dependencies = with pkgs.python3Packages; [
      playwright
      pydantic
      requests
    ];
  };

  # Amazon invoices: woob's amazon module can't follow amazon.fr's two-page
  # sign-in; amazon-orders can (see nicos_scripts/paperless/amazon_bills.py).
  amazon-auth = pkgs.python3Packages.buildPythonPackage rec {
    pname = "amazon-auth";
    # renovate: datasource=pypi depName=amazon-auth
    version = "1.1.3";
    format = "wheel";
    src = pkgs.python3Packages.fetchPypi {
      pname = "amazon_auth";
      inherit version format;
      dist = "py3";
      python = "py3";
      hash = "sha256-+aiUeKzlI9Q8mENvvUJwO9lflOXXVQj1dm9dG62baNA=";
    };
    dependencies = with pkgs.python3Packages; [
      beautifulsoup4
      click
      pillow
      playwright
      pyotp
      pyyaml
      requests
    ];
    pythonImportsCheck = [ "amazonauth" ];
  };
  amazon-orders = pkgs.python3Packages.buildPythonPackage rec {
    pname = "amazon-orders";
    # renovate: datasource=pypi depName=amazon-orders
    version = "6.0.2";
    format = "wheel";
    src = pkgs.python3Packages.fetchPypi {
      pname = "amazon_orders";
      inherit version format;
      dist = "py3";
      python = "py3";
      hash = "sha256-Hnsq/7LhH+v/iX2DJH+WZ5lCfSeZnvjssvdSXTcu0Aw=";
    };
    dependencies = with pkgs.python3Packages; [
      amazon-auth
      beautifulsoup4
      click
      pillow
      pyotp
      python-dateutil
      pyyaml
      requests
    ];
    pythonImportsCheck = [ "amazonorders" ];
  };
  # cryptography: the Vaultwarden org key that opens the login.
  amazonPython = pkgs.python3.withPackages (ps: [
    amazon-orders
    ps.cryptography
  ]);

  # Carry a feeder's dedup ledger over from its papra-* predecessor, once.
  carryState = old: new: ''
    if [ -e ${old} ] && [ ! -e ${new} ]; then cp ${old} ${new}; fi
  '';
in
{
  disabledModules = [ "services/misc/paperless.nix" ];
  imports = [ "${unstablePkgs.path}/nixos/modules/services/misc/paperless.nix" ];

  services.paperless = {
    enable = true;
    # pkgs.paperless-ngx is unstable's (overlays.nix).
    package = pkgs.paperless-ngx;
    # null = every language, the cached build. A short list rebuilds tesseract,
    # ocrmypdf and paperless (with its test suite) on the Pi's CI runner.
    tesseractLanguages = null;
    address = "127.0.0.1";
    port = backendPort;
    inherit mediaDir;
    consumptionDir = consumeDir;
    passwordFile = adminPasswordFile;
    database.createLocally = true;

    settings = {
      PAPERLESS_URL = appUrl;
      # PAPERLESS_URL alone allows only the tailnet name; the ready probe,
      # setup, the import and woob all call 127.0.0.1.
      PAPERLESS_ALLOWED_HOSTS = "${tailnetFqdn},127.0.0.1,localhost";
      PAPERLESS_ADMIN_USER = adminUser;
      PAPERLESS_TIME_ZONE = "Europe/Paris";
      # Shared Redis; db 4 (sure 2, dawarich 3, gramps-web 6, reactive-resume 7).
      PAPERLESS_REDIS = "redis://${redisHost}:${toString redisPort}/4";

      PAPERLESS_SCRATCH_DIR = scratchDir;
      # v3 only warns on a known checksum: the Gmail backfill, a re-dropped
      # inbox file or a retried upload would all file the same bill twice.
      PAPERLESS_CONSUMER_DELETE_DUPLICATES = true;

      PAPERLESS_OCR_LANGUAGE = "fra+eng";
      # One of everything: the Pi has 3.9 GB and OCR is the peak.
      PAPERLESS_TASK_WORKERS = 1;
      PAPERLESS_THREADS_PER_WORKER = 1;
      PAPERLESS_WEBSERVER_WORKERS = 1;
      PAPERLESS_OCR_CLEAN = "none";
      PAPERLESS_ENABLE_NLTK = false;

      # The Nextcloud archive tree: <Type>/<Year>/<Title>; no type yet (the AI
      # failed or is pending) files under "À classer". Identity-like types use
      # the "Sans année" storage path (paperless-import-papra) instead.
      PAPERLESS_FILENAME_FORMAT = ''{% if document_type == "none" %}À classer{% else %}{{ document_type }}{% endif %}/{{ created_year }}/{{ title }}'';
      PAPERLESS_FILENAME_FORMAT_REMOVE_NONE = true;
      # Feeders name files "YYYY-MM-DD …": take that date before parsing the text,
      # which on ID papers and tickets finds a date of birth first.
      PAPERLESS_FILENAME_DATE_ORDER = "YMD";

      # paperless-drain fetches mail: beat only ticks while the stack is awake.
      PAPERLESS_EMAIL_TASK_CRON = "disable";

      # AI suggestions straight to beast's Ollama, never a cloud model: these are
      # bank, tax and ID documents. The ollama backend sends a JSON schema and
      # num_ctx; long OCR text needs more than the 8192 default. Beast down = no
      # suggestion; the classifier trained on the imported tags still tags.
      PAPERLESS_AI_ENABLED = true;
      PAPERLESS_AI_LLM_BACKEND = "ollama";
      PAPERLESS_AI_LLM_ENDPOINT = beastOllamaUrl;
      # 87% right types on a 61-document bench of hard cases (2026-12), ~3.5 s
      # each. Text only: Paperless sends the OCR text, not the image.
      PAPERLESS_AI_LLM_MODEL = "qwen3.8:27b";
      PAPERLESS_AI_LLM_CONTEXT_SIZE = 16384;
      PAPERLESS_AI_LLM_REQUEST_TIMEOUT = 300;

      # Pocket ID login; an account is never created from it. Link it once from
      # the profile page after a password login.
      PAPERLESS_APPS = "allauth.socialaccount.providers.openid_connect";
      PAPERLESS_SOCIALACCOUNT_ALLOW_SIGNUPS = false;
    };
  };

  systemd.services = lib.mkMerge [
    (lib.genAttrs stackUnits (_: {
      serviceConfig = {
        # PAPERLESS_IGNORE_DATES (dates of birth) lives in agenix, not here.
        EnvironmentFile = [ config.age.secrets.paperless-env.path ];
        # The RPi5 kernel has no user namespaces.
        PrivateUsers = lib.mkForce false;
        # Group-readable files, for the Nextcloud archive (nextcloud is in the
        # paperless group). Upstream's 0066 makes them owner-only.
        UMask = lib.mkForce "0027";
      };
    }))
    {
      # Redis is shared over TCP, so no unit may lose the network.
      paperless-scheduler.serviceConfig.PrivateNetwork = lib.mkForce false;
      paperless-consumer.serviceConfig.PrivateNetwork = lib.mkForce false;

      # Solo pool: no prefork child per task, one Python process instead of two.
      paperless-task-queue.serviceConfig.ExecStart = lib.mkForce "${cfg.package}/bin/celery --app paperless worker --pool=solo --loglevel INFO";

      paperless-web = {
        after = [ "pocket-id-clients.service" ];
        wants = [ "pocket-id-clients.service" ];
        serviceConfig = {
          RuntimeDirectory = "paperless-sso";
          RuntimeDirectoryMode = "0700";
          ExecStartPre = [ "+${lib.getExe ssoEnv}" ];
          ExecStartPost = [ "+${pkgs.systemd}/bin/systemctl start --no-block paperless-setup.service" ];
          EnvironmentFile = [ "-${ssoEnvFile}" ];
        };
      };

      # The scheduler is upstream's boot entry point and pulls in the rest; here
      # the whole stack comes up on demand behind the proxy instead.
      paperless-scheduler.wants = lib.mkForce [ ];

      # The ready probe waits up to 600 s on a cold start; systemd's default
      # 90 s start timeout would kill it first.
      paperless-proxy.serviceConfig.TimeoutStartSec = "11min";

      # ── DB-only config: mail accounts, mail rules, AI workflow ─────────────
      # Runs on every wake (paperless-web's ExecStartPost below), never at
      # boot or on a switch: a oneshot in multi-user.target that waits for a
      # broken Paperless held the whole activation (and every later deploy).
      paperless-setup = {
        description = "Reconcile Paperless mail rules and workflows";
        after = [ "paperless-proxy.socket" ];
        requires = [ "paperless-proxy.socket" ];
        environment = apiEnv // {
          PAPERLESS_MAIL_FILE = config.age.secrets.paperless-mail.path;
        };
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          ExecStartPre = wake;
          ExecStart = "${pkgs.nicos-scripts}/bin/paperless-setup";
          TimeoutStartSec = "20min";
        };
      };

      # ── One-way Papra import, rerun hourly until Paperless confirms every
      # document; then the `complete` file (or deleting papra's DB) stops it.
      paperless-import-papra = {
        description = "Import the Papra archive into Paperless";
        after = [ "paperless-setup.service" ];
        wants = [ "paperless-setup.service" ];
        unitConfig.ConditionPathExists = [
          "/var/lib/papra/db.sqlite"
          "!/var/lib/paperless-import-papra/complete"
        ];
        environment = apiEnv // {
          PAPRA_DB = "/var/lib/papra/db.sqlite";
          PAPRA_DOCUMENTS_ROOT = "/mnt/data/papra/documents";
          PAPRA_ARCHIVE_RULES_FILE = config.age.secrets.papra-archive-rules.path;
          PAPERLESS_IMPORT_STATE = "/var/lib/paperless-import-papra/imported.json";
          PAPERLESS_IMPORT_APPLY = "1";
        };
        # Files Papra had not ingested yet (it only did so while awake): the
        # feeders already marked them sent, so hand them to Paperless directly.
        preStart = ''
          if [ -d ${papraIngestion} ]; then
            find ${papraIngestion} -mindepth 2 -maxdepth 2 -type f ! -name '.*' -print0 |
              while IFS= read -r -d "" f; do
                chown paperless:paperless "$f"
                mv -n "$f" ${consumeDir}/ && echo "moved ''${f##*/} to the consume folder"
              done
          fi
        '';
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          StateDirectory = "paperless-import-papra";
          ExecStartPre = wake;
          ExecStart = "${pkgs.nicos-scripts}/bin/paperless-import-papra";
          # Hours of OCR are now queued: keep the stack awake through them.
          ExecStartPost = "${pkgs.systemd}/bin/systemctl start --no-block paperless-drain.service";
        };
      };

      # ── Mail fetch + keep awake while work is queued ───────────────────────
      paperless-drain = {
        description = "Fetch Paperless mail and keep it awake until its queue drains";
        after = [
          "paperless-proxy.socket"
          "network-online.target"
        ];
        wants = [ "network-online.target" ];
        unitConfig.ConditionMemoryPressure = "10%/1min";
        environment = {
          PROXY_URL = loginUrl;
          CONSUME_DIR = consumeDir;
          MAX_SECONDS = "21600";
        };
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          ExecStart = lib.getExe drain;
          TimeoutStartSec = "7h";
        };
      };

      # ── Nextcloud inbox feeder ──────────────────────────────────────────────
      paperless-inbox-watch = {
        description = "Feed the Nextcloud inbox into Paperless, rescan its folder";
        path = [
          pkgs.coreutils
          pkgs.findutils
          pkgs.gnugrep
          pkgs.util-linux
          config.services.postgresql.package
        ];
        environment = {
          PAPERLESS_INBOX = ncInbox;
          PAPERLESS_INBOX_DEST = consumeDir;
          ARCHIVE_DIR = originalsDir;
          OCC = occ;
          NC_USER = ncUser;
          NC_SCAN_FOLDERS = "${archiveMount}\n${inboxFolder}";
        };
        preStart = carryState "/var/lib/papra-inbox-watch/seen" "/var/lib/paperless-inbox-watch/seen";
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          ExecStart = "${pkgs.bash}/bin/bash ${../scripts/paperless-inbox-watch.sh}";
          StateDirectory = "paperless-inbox-watch";
        };
      };

      # ── Proton label feeder (hydroxide IMAP) ────────────────────────────────
      # Mail Nico labels `documents` in Proton; travel-cal-sync files the rest.
      paperless-proton-poll = {
        description = "Feed Proton mail labelled documents into Paperless";
        after = [
          "hydroxide.service"
          "network-online.target"
        ];
        wants = [ "network-online.target" ];
        unitConfig.ConditionMemoryPressure = "10%/1min";
        environment.PAPERLESS_PROTON_DEST = consumeDir;
        preStart = carryState "/var/lib/papra-proton-poll/seen" "/var/lib/paperless-proton-poll/seen";
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          ExecStart = "${pkgs.nicos-scripts}/bin/paperless-proton-poll";
          StateDirectory = "paperless-proton-poll";
        };
      };

      # ── Portal bills via woob (one backend per portal, see woob_bills.py) ──
      # Backends live in agenix paperless-woob; their logins are read at each
      # run from the Vaultwarden Agents org (vault-agent's bot). With no backend
      # it is a no-op. A portal asking for a code fails the unit (alert) and is
      # retried the next day; the cookies and 2FA trust persist in the state dir.
      # No timer: a daily T3 scheduled task on beast starts it (nsimon may, see
      # agent-access.nix) and reads the run's log from woobReport.
      paperless-woob = {
        description = "Fetch portal bills with woob into Paperless";
        after = [
          "paperless-proxy.socket"
          "network-online.target"
          "vaultwarden-proxy.socket"
        ];
        wants = [ "network-online.target" ];
        unitConfig.ConditionMemoryPressure = "10%/1min";
        environment = apiEnv // {
          PAPERLESS_WOOB_FILE = config.age.secrets.paperless-woob.path;
          PAPERLESS_WOOB_MODULES = woobModules;
          # Mailed login codes (impots.gouv), read from the Proton bridge.
          WOOB_OTP_CMD = "${woobPython}/bin/python -m nicos_scripts.paperless.mail_otp";
          PAPERLESS_WOOB_STATE_DIR = "/var/lib/paperless-woob";
          VAULT_URL = "http://127.0.0.1:8222/vaultwarden";
          VAULT_AGENT_EMAIL = "${username}+agents@pm.me";
          VAULT_AGENT_PASSWORD_FILE = config.age.secrets.vaultwarden-agent-password.path;
          PYTHONPATH = "${pkgs.nicos-scripts}/${pkgs.python3.sitePackages}";
        };
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          StateDirectory = "paperless-woob";
          StateDirectoryMode = "0700";
          ExecStart = "${woobPython}/bin/python -m nicos_scripts.paperless.woob_bills";
          # Uploads queue OCR: keep the stack awake until it is done.
          ExecStartPost = "${pkgs.systemd}/bin/systemctl start --no-block paperless-drain.service";
          TimeoutStartSec = "1h";
          # Runs on success and failure, after the main process.
          ExecStopPost = "${writeReport woobReport}";
        };
      };

      # ── Ameli statements via ameli-cli (see ameli_sync.py) ──
      # Unattended once the Chromium profile in the state dir is a trusted
      # device (first login by hand: emailed code + "trust this device", ~6
      # months). Started by the T3 task on beast, like paperless-woob.
      paperless-ameli = {
        description = "Fetch Ameli statements with ameli-cli into Paperless";
        after = [
          "paperless-proxy.socket"
          "network-online.target"
          "vaultwarden-proxy.socket"
        ];
        wants = [ "network-online.target" ];
        unitConfig.ConditionMemoryPressure = "10%/1min";
        path = [ pkgs.chromium ]; # ameli-cli looks it up as `chromium`
        environment = apiEnv // {
          PAPERLESS_PASSWORD_FILE = "%d/paperless";
          PAPERLESS_AMELI_STATE_DIR = "/var/lib/paperless-ameli";
          AMELI_CLI = "${pkgs.xvfb-run}/bin/xvfb-run -a -s '-screen 0 1280x900x24' ${ameli-cli}/bin/ameli-cli";
          AMELI_VAULT_ITEM = "Ameli";
          AMELI_CORRESPONDENT = "Ameli";
          AMELI_DOCUMENT_TYPE = "Assurance maladie";
          # Older statements were imported by hand (2026-12-14).
          AMELI_SINCE = "2026-11-01";
          VAULT_URL = "http://127.0.0.1:8222/vaultwarden";
          VAULT_AGENT_EMAIL = "${username}+agents@pm.me";
          VAULT_AGENT_PASSWORD_FILE = "%d/vault";
          PYTHONPATH = "${pkgs.nicos-scripts}/${pkgs.python3.sitePackages}";
          HOME = "/var/lib/paperless-ameli";
        };
        serviceConfig = {
          Type = "oneshot";
          # Chromium keeps its sandbox: no root.
          DynamicUser = true;
          LoadCredential = [
            "paperless:${apiEnv.PAPERLESS_PASSWORD_FILE}"
            "vault:${config.age.secrets.vaultwarden-agent-password.path}"
          ];
          StateDirectory = "paperless-ameli";
          StateDirectoryMode = "0700";
          ExecStart = "${woobPython}/bin/python -m nicos_scripts.paperless.ameli_sync";
          ExecStartPost = "+${pkgs.systemd}/bin/systemctl start --no-block paperless-drain.service";
          # ameli-cli waits 10 min for a login code before giving up.
          TimeoutStartSec = "30min";
          ExecStopPost = "+${writeReport "${reportDir}/ameli.log"}";
        };
      };

      # ── Amazon invoice PDFs via amazon-orders (see amazon_bills.py) ──
      # Login and authenticator key from the vault item; the session cookies
      # persist in the state dir. Started by the T3 task on beast, like
      # paperless-woob. Backfill once by hand with AMAZON_LOOKBACK_DAYS=0.
      paperless-amazon = {
        description = "Fetch Amazon invoices with amazon-orders into Paperless";
        after = [
          "paperless-proxy.socket"
          "network-online.target"
          "vaultwarden-proxy.socket"
        ];
        wants = [ "network-online.target" ];
        unitConfig.ConditionMemoryPressure = "10%/1min";
        environment = apiEnv // {
          PAPERLESS_PASSWORD_FILE = "%d/paperless";
          PAPERLESS_AMAZON_STATE_DIR = "/var/lib/paperless-amazon";
          AMAZON_VAULT_ITEM = "Amazon";
          AMAZON_DOMAIN = "amazon.fr";
          AMAZON_CORRESPONDENT = "Amazon";
          AMAZON_DOCUMENT_TYPE = "Facture";
          AMAZON_BROWSER = "${pkgs.chromium}/bin/chromium";
          VAULT_URL = "http://127.0.0.1:8222/vaultwarden";
          VAULT_AGENT_EMAIL = "${username}+agents@pm.me";
          VAULT_AGENT_PASSWORD_FILE = "%d/vault";
          PYTHONPATH = "${pkgs.nicos-scripts}/${pkgs.python3.sitePackages}";
          HOME = "/var/lib/paperless-amazon";
        };
        serviceConfig = {
          Type = "oneshot";
          # Chromium keeps its sandbox: no root.
          DynamicUser = true;
          LoadCredential = [
            "paperless:${apiEnv.PAPERLESS_PASSWORD_FILE}"
            "vault:${config.age.secrets.vaultwarden-agent-password.path}"
          ];
          StateDirectory = "paperless-amazon";
          StateDirectoryMode = "0700";
          ExecStart = "${amazonPython}/bin/python -m nicos_scripts.paperless.amazon_bills";
          ExecStartPost = "+${pkgs.systemd}/bin/systemctl start --no-block paperless-drain.service";
          TimeoutStartSec = "1h";
          ExecStopPost = "+${writeReport "${reportDir}/amazon.log"}";
        };
      };

      # ── Read-only Nextcloud archive of the originals ───────────────────────
      # files_external is in nextcloud.nix's appsToKeep.
      paperless-nc-archive-mount = {
        description = "Mount the Paperless originals into Nextcloud, read-only";
        wantedBy = [ "multi-user.target" ];
        after = [
          "nextcloud-setup.service"
          "systemd-tmpfiles-setup.service"
        ];
        requires = [ "nextcloud-setup.service" ];
        environment = {
          OCC = occ;
          ARCHIVE_DIR = originalsDir;
          ARCHIVE_MOUNT = archiveMount;
          NC_USER = ncUser;
          NC_FILES = ncFiles;
          # Nextcloud's internal nginx vhost (nextcloud.nix); it answers to the
          # tailnet name only.
          NC_URL = "http://127.0.0.1:8091";
          NC_HOST = tailnetFqdn;
          STALE_MOUNTS = "PAPRA ARCHIVE\nPAPERLESS ARCHIVE";
          FAVORITES = "${archiveMount}\n${inboxFolder}";
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "root";
          ExecStart = lib.getExe archiveMountScript;
        };
      };
    }
  ];

  systemd.timers = {
    paperless-drain = {
      description = "Fetch Paperless mail and drain its queue";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "10min";
        # Bills can wait; each run starts Django once for the mail fetch.
        OnUnitActiveSec = "30min";
        Persistent = true;
      };
    };
    paperless-import-papra = {
      description = "Run and check the Papra import";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "1h";
      };
    };
    paperless-inbox-watch = {
      description = "Poll the Nextcloud inbox";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitActiveSec = "2min";
        Persistent = true;
      };
    };
    paperless-proton-poll = {
      description = "Poll Proton for mail labelled documents";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "4min";
        # Each run peaks at ~277 MiB and keeps hydroxide awake.
        OnUnitActiveSec = "30min";
        Persistent = true;
      };
    };
  };

  # nextcloud reads the originals through the group bit; nothing writes there
  # but paperless.
  users.users.nextcloud.extraGroups = [ "paperless" ];

  systemd.tmpfiles.settings."10-paperless-root" = {
    "${root}".d = {
      user = "paperless";
      group = "paperless";
      mode = "0750";
    };
    "${scratchDir}".d = {
      user = "paperless";
      group = "paperless";
      mode = "0750";
    };
    # The last woob run's log, read by nsimon (the T3 task on beast).
    "${reportDir}".d = {
      user = username;
      group = "users";
      mode = "0700";
    };
    # paperless-ai's reports and proposals: titles of personal documents.
    "${aiState}".d = {
      user = "root";
      group = "root";
      mode = "0700";
    };
  };

  environment.systemPackages = [ paperlessAi ];

  nic.sso.clients.paperless = {
    name = "Paperless";
    callbackUrls = [ "${appUrl}/accounts/oidc/pocket-id/login/callback/" ];
    launchUrl = appUrl;
    secretGroup = "root"; # read by the root ExecStartPre
  };

  # ── Socket-activated idle sleep (hosts/rpi5/lib/socket-activate.nix) ───────
  # The whole stack sleeps with the web tier; paperless-drain wakes it for mail
  # and queued work. A cold start runs migrations first, hence the long probe.
  services.socketActivate.paperless = {
    enable = true;
    realUnit = "paperless-web.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString backendPort}";
    idleSec = 600;
    readyProbe = {
      url = "http://127.0.0.1:${toString backendPort}/accounts/login/";
      expectStatus = 200;
      timeoutSec = 600;
    };
    workers = {
      "paperless-task-queue.service".policy = "sleepWith";
      "paperless-consumer.service".policy = "sleepWith";
      "paperless-scheduler.service".policy = "sleepWith";
    };
  };

  nic.services.paperless = {
    backup = [
      "postgres"
      "mnt-data"
    ];
    postgresDatabases = [ "paperless" ];
    appUnits = map (u: "${u}.service") stackUnits;

    public = {
      order = 80;
      port = externalPort;
      backend = proxyUrl;
      tile = {
        name = "Paperless";
        icon = "paperless-ngx.svg";
        group = "Docs & media";
        description = "Document archive (bills, payslips, tax)";
        # Read from Postgres (:8087/paperless), so the hourly poll never wakes it.
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/paperless";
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
              field = "pages";
              label = "Pages";
              format = "number";
            }
          ];
        };
      };
    };
  };
}
