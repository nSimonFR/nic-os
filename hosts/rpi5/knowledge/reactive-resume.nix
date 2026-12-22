# Reactive Resume — self-hosted resume builder, native (no container).
#
# Packaging + the app service itself now live in the reactive-resume-nix flake
# (github:nSimonFR/reactive-resume-nix, `services.reactive-resume`), same model
# as sure-nix / airtrail-nix. This file is the nic-os-side GLUE only:
#   * PostgreSQL database + role (reuses the shared cluster; no Redis, no S3).
#   * reactive-resume-pg-setup — sets the role password + DB ownership from agenix.
#   * reactive-resume-env — writes the runtime env file (DATABASE_URL + AUTH_SECRET).
#   * services.reactive-resume — the flake module, wired to the above.
#   * socket-activated idle-sleep (hosts/rpi5/lib/socket-activate.nix): the backend
#     binds 127.0.0.1:13337 and a proxy on 127.0.0.1:13336 (what the 443 nginx
#     path-mux front-proxy /rxresume/ → here) wakes it on first request and stops
#     it after 10 min idle — reclaiming its ~367 MB RSS on this 4 GB Pi. The AI
#     assistant IS enabled (REDIS_URL → shared Redis DB 7 + ENCRYPTION_SECRET),
#     which adds long-lived SSE while a chat is open; socket-activation stays
#     safe because that activity resets the idle timer and idle-stop only fires once
#     the chat closes. JWT auth (stable AUTH_SECRET) survives a cold wake.
#     Public exposure means internet scanners can wake it more often than tailnet.
#
# v6 (6.1.x): migrations still self-apply on boot, so there is no migrate oneshot.
# The v6 migrations drop columns v5 reads: a v5 binary cannot run against a migrated
# DB, so rolling back means restoring the pre-upgrade dump (PR runbook).
# MCP: v6 serves a stateless streamable-HTTP MCP at /mcp (x-api-key or OAuth), so it
# is https://<tailnet>/rxresume/mcp publicly and http://rxresume-<account>.home.arpa:13336/mcp
# through Agent Vault (agent-vault.nix already injects x-api-key for that host).
# OAuth sign-in for MCP clients is NOT supported under the /rxresume sub-path (its
# well-known metadata lives at the domain root): use an API key.
{
  config,
  lib,
  pgHost,
  pgPort,
  redisHost,
  redisPort,
  tailnetFqdn,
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
      # AI providers (Settings → AI): allow a provider baseURL on the Aperture
      # gate (http://ai.gate-mintaka.ts.net/v1 → tiny-llm-gate, so RxResume's AI
      # traffic shows up in Aperture's observability). The base URL is a per-user
      # runtime setting stored in the `ai_providers` DB table (base_url column),
      # NOT a nix env — update it there, not here. Without this flag the AI
      # url-policy rejects the non-https / private-host base URL. RxResume's AI is
      # chat/messages-only (Anthropic claude-haiku-4-5), so it routes cleanly
      # through Aperture (no embeddings → no /v1/embeddings 404). ENCRYPTION_SECRET
      # (from the env file) enables the AI-providers feature.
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
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/reactiveresume";
          refreshInterval = 3600000;
          mappings = [
            # `Users` was 2 and `Views` was 0 — nothing here has ever been published,
            # so the view counter is unreachable and could never carry information.
            # `Updated` is an AGE rather than a count-in-window because editing a CV
            # is an every-few-months act: "edited in 30 days" reads 0 here and
            # "in 90 days" reads all 14, so no fixed window fits. `Public` stays at 0
            # deliberately — like beszel's Alerts it is an alarm, not a statistic:
            # nothing should be on the public internet, and a 1 is worth seeing.
            {
              field = "resumes";
              label = "Resumes";
              format = "number";
            }
            {
              field = "updated";
              label = "Updated";
              format = "number";
              suffix = "d ago";
            }
            {
              field = "public";
              label = "Public";
              format = "number";
            }
          ];
        };
      };
    };
  };
}
