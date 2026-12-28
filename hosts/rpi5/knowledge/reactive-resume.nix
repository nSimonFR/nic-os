# Reactive Resume: package and service come from the reactive-resume-nix flake; this file adds
# the database, the runtime env (DATABASE_URL, AUTH_SECRET) and idle sleep (~367 MB RSS): the
# 443 path-mux's /rxresume/ → 127.0.0.1:13336 (proxy) → 13337. An open AI chat (SSE) keeps it
# awake; logins survive a wake (stable AUTH_SECRET).
#
# Migrations run at boot. v6 dropped columns v5 reads, so going back means restoring a dump.
# MCP is at <publicUrl>/mcp, and http://rxresume-<account>.home.arpa:13336/mcp through OneCLI,
# which injects x-api-key. Use an API key: OAuth for MCP clients can't work on a sub-path.
{
  config,
  lib,
  pgHost,
  pgPort,
  redisHost,
  redisPort,
  tailnetFqdn,
  tileStat,
  ...
}:
let
  dbUser = "reactive_resume"; # postgres role == db name (no hyphen quoting needed)
  dbName = "reactive_resume";
  dataDir = "/var/lib/reactive-resume";

  backendPort = 13337; # real Node bind (localhost only)
  proxyPort = 13336; # socket-activate proxy listen; front-proxy /rxresume/ → here
  # Served publicly behind the 443 nginx path-mux (front-proxy.nix) at /rxresume.
  # appUrl carries the sub-path (server builds absolute PDF/storage/share URLs
  # from it) and basePath is the Vite build-time base — the two MUST match.
  basePath = "/rxresume";
  appUrl = "https://${tailnetFqdn}${basePath}";

  envFile = "/run/reactive-resume/env";
  sso = config.nic.sso.clients.reactive-resume;
in
{
  # ── PostgreSQL: reactive_resume database + role ───────────────────────────
  # restartTriggers: rerun ALTER USER when the password rotates. Without it the
  # RemainAfterExit oneshot stays "active" and Postgres keeps the OLD password
  # while reactive-resume-env + the app pick up the NEW one → auth failure on
  # restart. The app's After=reactive-resume-pg-setup ordering makes this rerun
  # first.
  nic.pgRole.reactive-resume = {
    db = dbName;
    user = dbUser;
    passwordFile = "/run/agenix/reactive-resume-db-password";
    restartTriggers = [ config.age.secrets.reactive-resume-db-password.file ];
    description = "Set reactive_resume PostgreSQL password + ownership";
  };

  # ── Runtime env file (DATABASE_URL with password + AUTH_SECRET) ───────────
  # Pattern from homepage-stats-env. Written by root; the
  # EnvironmentFile is read by systemd (as root) before dropping to ${osUser},
  # so root-only 0400 is sufficient. We mkdir /run/reactive-resume in-script
  # (no RuntimeDirectory=) to avoid the known RuntimeDirectory-wipe crash-loop.
  systemd.services.reactive-resume-env = {
    description = "Generate Reactive Resume environment file with secrets";
    wantedBy = [ "multi-user.target" ];
    before = [ "reactive-resume.service" ];
    restartTriggers = [
      config.age.secrets.reactive-resume-db-password.file
      config.age.secrets.reactive-resume-auth-secret.file
      config.age.secrets.reactive-resume-encryption-secret.file
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      mkdir -p /run/reactive-resume
      db_password=$(cat /run/agenix/reactive-resume-db-password)
      auth_secret=$(cat /run/agenix/reactive-resume-auth-secret)
      encryption_secret=$(cat /run/agenix/reactive-resume-encryption-secret)
      cat > ${envFile} <<ENVEOF
      DATABASE_URL=postgresql://${dbUser}:$db_password@${pgHost}:${toString pgPort}/${dbName}
      AUTH_SECRET=$auth_secret
      ENCRYPTION_SECRET=$encryption_secret
      ENVEOF
      chmod 0400 ${envFile}
    '';
  };

  # ── Application (reactive-resume-nix flake module) ────────────────────────
  # The module owns the service user/group, state tmpfiles, and the systemd unit
  # (with the hardening block). We supply the bind, storage path, env file, and
  # the Pi-friendly feature flags / heap tuning.
  services.reactive-resume = {
    enable = true;
    host = "127.0.0.1";
    port = backendPort;
    inherit appUrl;
    # Build the SPA for the /rxresume sub-path (Vite base + router basepath +
    # client/server URL bases). Rebuilds the package from the reactive-resume-nix
    # base-path patch. MUST end with a slash and match appUrl's path.
    appBasePath = "${basePath}/";
    storagePath = "${dataDir}/data";
    environmentFile = envFile;
    settings = {
      # Recommended on constrained hardware (upstream .env.example): skip sharp.
      FLAG_DISABLE_IMAGE_PROCESSING = "true";
      # nginx (front-proxy) appends the client to X-Forwarded-For and the
      # socket-activate proxy relays it over loopback: trust only that hop, so
      # v6's per-visitor auth/API rate limits key on the real client, not 127.0.0.1.
      TRUSTED_PROXIES = "127.0.0.1";
      # Single-user instance: no public registration (existing users unaffected).
      FLAG_DISABLE_SIGNUPS = "true";
      # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix). The secret
      # comes from the optional sso.envFile below, read on every start (each
      # wake from idle sleep), so a late secret is picked up on the next wake.
      # Discovery runs at sign-in, not at boot.
      # Links by email only when the local account's email is verified.
      OAUTH_PROVIDER_NAME = "Pocket ID";
      OAUTH_CLIENT_ID = "reactive-resume";
      OAUTH_DISCOVERY_URL = "${config.nic.sso.issuer}/.well-known/openid-configuration";
      # Upstream's gateway hides the api_* schemas behind search + execute;
      # curated tools stay listed without exceeding Hermes' 1 MiB SSE limit.
      MCP_API_TOOLS = "search";
      # Lets an AI provider use the Aperture gate, which the URL policy rejects otherwise (plain
      # http, private host). The base URL itself is in the `ai_providers` table, set in Settings → AI.
      FLAG_ALLOW_UNSAFE_AI_BASE_URL = "true";
      # AI assistant: ENCRYPTION_SECRET is required; Redis is optional in v6 but
      # lets a reply stream resume after a reload and shares rate limits. Shared
      # Redis (databases.nix) on a spare DB index (0-6 are used by
      # immich/dawarich/nextcloud/etc.). Long-lived SSE while a chat is open
      # is fine under socket-activation (activity resets the idle timer), but
      # assistant/career jobs only run while the service is awake (HTTP-woken).
      REDIS_URL = "redis://${redisHost}:${toString redisPort}/7";
      # 4 GiB RPi5 memory hygiene (mirrors sure.nix).
      NODE_OPTIONS = "--max-old-space-size=384";
      MALLOC_ARENA_MAX = "2";
    };
  };

  # Augment the flake module's service with nic-os ordering + secret triggers.
  # The env/pg-setup oneshots keep their own wantedBy=multi-user.target, so they
  # run at boot and are ready ("active (exited)") before the first cold wake.
  systemd.services.reactive-resume = {
    after = [
      "reactive-resume-pg-setup.service"
      "reactive-resume-env.service"
      "pocket-id-clients.service"
    ];
    wants = [ "pocket-id-clients.service" ];
    # Optional Pocket ID secret, re-read on every start (see OAUTH_* above).
    serviceConfig.EnvironmentFile = lib.mkForce [
      envFile
      "-${sso.envFile}"
    ];
    requires = [
      "reactive-resume-pg-setup.service"
      "reactive-resume-env.service"
    ];
    restartTriggers = [
      config.age.secrets.reactive-resume-db-password.file
      config.age.secrets.reactive-resume-auth-secret.file
      config.age.secrets.reactive-resume-encryption-secret.file
    ];
  };

  nic.sso.clients.reactive-resume = {
    name = "Reactive Resume";
    allowedGroups = [ "family" ]; # Alfie too
    callbackUrls = [ "${appUrl}/api/auth/callback/custom" ];
    launchUrl = appUrl;
    secretGroup = "root"; # read by systemd (EnvironmentFile)
    envVar = "OAUTH_CLIENT_SECRET";
  };

  # ── Socket-activated idle sleep (hosts/rpi5/lib/socket-activate.nix) ────────────
  # Proxy on :13336 lazily starts reactive-resume.service on first connection and
  # stops it after idleSec. readyProbe gates on /api/health because the Node
  # server binds ~30s after systemd "active" (startup + idempotent boot
  # migrations) — the proxy holds the first connection until the backend answers.
  services.socketActivate.reactive-resume = {
    enable = true;
    realUnit = "reactive-resume.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString backendPort}";
    idleSec = 600;
    readyProbe = {
      url = "http://127.0.0.1:${toString backendPort}/api/health";
      expectStatus = 200;
      timeoutSec = 120;
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.reactive-resume = {
    backup = [ "postgres" ];
    postgresDatabases = [ "reactive_resume" ];
    appUnits = [ "reactive-resume.service" ];

    # Prefix STRIPPED by front-proxy.nix — the server is root-native; the SPA is
    # built with Vite base=/rxresume/ so the browser requests everything under
    # /rxresume/, and the server's browser-facing URLs carry it via APP_URL.
    public = {
      order = 200;
      port = 443;
      backend = "http://127.0.0.1:13336";
      proxied = true;
      authenticated = true;
      muxPath = basePath;
      tile = {
        name = "Reactive Resume";
        icon = "reactive-resume.svg";
        group = "Dev & AI";
        description = "Resume builder";
        # Queries Reactive Resume's Postgres directly (scram auth via agenix
        # password). Postgres isn't socket-activated, so this never wakes the Node
        # service either.
        # Public should stay at 0: it is an alarm, not a statistic.
        stats = {
          key = "reactiveresume";
          fields = [
            (tileStat "resumes" "Resumes" "number")
            (tileStat "updated" "Updated" "number" // { suffix = "d ago"; })
            (tileStat "public" "Public" "number")
          ];
        };
      };
    };
  };
}
