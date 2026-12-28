# Wealthfolio, investment tracker, web edition: a static Axum binary + SPA from the upstream
# image (pkgs/services/wealthfolio.nix). SQLite at /var/lib/wealthfolio/wealthfolio.db,
# dumped by backups.nix. Always on: ~12 MB idle, less than a socket-activate proxy would save.
#
# The AI assistant is DB state, not config: one `app_settings` row (`ai_provider_settings`)
# points the "openai" provider at tiny-llm-gate (http://127.0.0.1:4001/v1). A rebuild changes
# neither the selected model nor its override. The server only sends tools to models in its
# built-in catalog, so every gate model needs a `tools` override, again after a DB restore:
#
#   curl -sb <cookiejar> -X PUT http://127.0.0.1:13345/api/v1/ai/providers/settings \
#     -H 'Content-Type: application/json' \
#     -d '{"providerId":"openai","modelCapabilityOverride":
#          {"modelId":"<model>","overrides":{"tools":true}}}'
#   curl … -d '{"providerId":"openai","selectedModel":"<model>"}'
#
# That needs a logged-in session. Without one: stop wealthfolio (it caches the row), back up
# and edit the row's JSON with sqlite3, start it again.
#
# Known and accepted: codex models fill optional string arguments with "", and
# get_asset_allocation reads an empty categoryId as a drill-down, so the assistant reports
# "€0 in holdings". Use the Allocation page. Claude is no way out: it rejects the
# `temperature` Wealthfolio always sends.
#
# Without WF_AUTH_PASSWORD_HASH the whole portfolio is served without a login. The hash and
# WF_SECRET_KEY (encrypts stored credentials) come from agenix.
{
  config,
  pkgs,
  lib,
  username,
  tileStat,
  ...
}:
let
  wealthfolio = pkgs.callPackage ../../../pkgs/services/wealthfolio.nix { };

  internalPort = 13345; # Axum bind (real backend, localhost only)
  # External tailnet HTTPS port: declared once in nic.services.wealthfolio.public
  # below, which also derives publicUrl.
in
{
  nic.sso.clients.wealthfolio = {
    name = "Wealthfolio";
    callbackUrls = [ "${config.nic.services.wealthfolio.public.publicUrl}/api/v1/auth/oidc/callback" ];
    launchUrl = config.nic.services.wealthfolio.public.publicUrl;
    secretGroup = "wealthfolio";
    envVar = "WF_OIDC_CLIENT_SECRET";
  };

  users.users.wealthfolio = {
    isSystemUser = true;
    group = "wealthfolio";
    description = "Wealthfolio portfolio tracker";
  };
  users.groups.wealthfolio = { };

  systemd.services.wealthfolio = {
    description = "Wealthfolio investment tracker";
    # EnvironmentFile is a fixed /run/agenix path: a rotated hash needs a restart.
    restartTriggers = [ config.age.secrets.wealthfolio-env.file ];
    after = [
      "network-online.target"
      "pocket-id-clients.service"
    ];
    wants = [
      "network-online.target"
      "pocket-id-clients.service"
    ];
    wantedBy = [ "multi-user.target" ];

    environment = {
      WF_LISTEN_ADDR = "127.0.0.1:${toString internalPort}";
      WF_DB_PATH = "/var/lib/wealthfolio/wealthfolio.db";
      # Default is the relative path "dist", resolved against CWD — point it at
      # the store copy instead of depending on WorkingDirectory.
      WF_STATIC_DIR = "${wealthfolio}/share/wealthfolio/dist";
      WF_ADDONS_DIR = "/var/lib/wealthfolio/addons";
      # Tailscale Serve terminates TLS in front of us, so the session cookie
      # must still be marked Secure even though our own listener is plain HTTP.
      WF_COOKIE_SECURE = "true";
      WF_AUTH_REQUIRED = "true";
      # NOT decoration: WF_CORS_ALLOW_ORIGINS defaults to "*", and the server
      # PANICS on startup rather than serving with a wildcard once auth is on
      # ("cannot be \"*\" when authentication is enabled"). Found by running the
      # binary with the real env before this landed; without it the unit would
      # have crash-looped on the first rebuild.
      WF_CORS_ALLOW_ORIGINS = config.nic.services.wealthfolio.public.publicUrl;
      # Default is 60 minutes. There is no refresh token — instead the cookie is
      # re-issued on any request past half the TTL, so an open tab never
      # expires, but the installed PWA (the only way onto this from a phone;
      # the native iOS app cannot point at a self-hosted server) hits a hard
      # 401 after an hour of not being opened. 30 days turns "log in every
      # time" into "log in monthly". No upper bound in config.rs.
      WF_AUTH_TOKEN_TTL_MINUTES = "43200";
      # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix), next to the
      # password. Single-user app: only Nico's (admin-set, verified) email may in.
      WF_OIDC_ISSUER_URL = config.nic.sso.issuer;
      WF_OIDC_CLIENT_ID = "wealthfolio";
      WF_OIDC_REDIRECT_URL = "${config.nic.services.wealthfolio.public.publicUrl}/api/v1/auth/oidc/callback";
      WF_OIDC_ALLOWED_EMAILS = "${username}@pm.me";
      # Agent access: the /mcp endpoint, off by default. Guarded by its own
      # bearer PAT with its own scope set — a session cookie is rejected there
      # and a PAT is rejected on /api/v1, so this grants nothing to the browser
      # and nothing to the sync.
      #
      # The PAT is minted READ-ONLY (accounts/holdings/performance/activities/
      # planning/health/classification). Sure is the writer; an agent that could
      # write here would be writing to a mirror that the next sync overwrites.
      WF_MCP_ENABLED = "true";
      # Host validation off: rmcp's default allowlist is loopback-only and
      # Hermes reaches this through the tailnet name. Safe because /mcp is
      # PAT-guarded, and browsers cannot attach an Authorization header
      # cross-site, so DNS rebinding buys nothing.
      WF_MCP_AUDIT_ENABLED = "true";
    };

    serviceConfig = {
      ExecStart = lib.getExe wealthfolio;
      # WF_SECRET_KEY + WF_AUTH_PASSWORD_HASH
      EnvironmentFile = [
        "/run/agenix/wealthfolio-env"
        "-${config.nic.sso.clients.wealthfolio.envFile}" # WF_OIDC_CLIENT_SECRET
      ];
      User = "wealthfolio";
      Group = "wealthfolio";
      StateDirectory = "wealthfolio";
      StateDirectoryMode = "0700";
      WorkingDirectory = "/var/lib/wealthfolio";
      Restart = "on-failure";
      RestartSec = "10s";

      # Hardening. The binary is static musl and touches nothing but its state
      # directory, the network (market data) and the clock.
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
        "~@resources"
      ];
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.wealthfolio = {
    backup = [ "unit" ];
    backupUnits = [ "wealthfolio-backup.service" ]; # backups.nix
    appUnits = [ "wealthfolio.service" ];

    public = {
      order = 20; # the other money tile; row 1 then runs on into the two map ones
      port = 3700;
      backend = "http://127.0.0.1:${toString internalPort}";
      tile = {
        name = "Wealthfolio";
        icon = "https://cdn.jsdelivr.net/gh/wealthfolio/wealthfolio@v3.6.3/apps/frontend/public/logo.svg";
        group = "Finance";
        description = "Investment portfolio tracker";
        # Text, brackets included: net worth (investments), invested (gain), 30-day return.
        # The return is the app's own `returns.valueReturn`: in HOLDINGS mode it gives no
        # amount, and deriving one from snapshots was wrong. See fetch_wealthfolio.
        stats = {
          key = "wealthfolio";
          fields = [
            (tileStat "net_worth" "Net Worth" "text")
            (tileStat "invested" "Invested" "text")
            (tileStat "return_30d" "30d" "text")
          ];
        };
      };
    };
  };
}
