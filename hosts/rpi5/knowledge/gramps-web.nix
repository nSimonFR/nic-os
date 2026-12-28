# Gramps Web (genealogy): the package and base service come from the gramps-web-nix flake;
# this adds shared Redis, the agenix secret and idle sleep.
# Its own Tailscale Serve port (5050), not the 443 path-mux: the SPA hardcodes absolute API
# paths and its service worker needs root scope (gramps-web#531).
# Socket-activated: gunicorn and the Celery worker (~400 MB) stop after 30 idle minutes.
# readyProbe on /ready covers the slow Gramps GI import.
{
  config,
  redisHost,
  redisPort,
  tailnetFqdn,
  tileStat,
  ...
}:
let
  backendPort = 15051; # gunicorn bind (module's host:port)
  proxyPort = 15050; # socket-activate proxy listen; Tailscale Serve 5050 → here
  origin = "https://${tailnetFqdn}:5050";
  sso = config.nic.sso.clients.gramps-web;
in
{
  services.gramps-web = {
    enable = true;
    host = "127.0.0.1";
    port = backendPort;
    # Multi-tree: serve several independent family trees (Dolou, Le Dreff, …) from
    # one instance. "*" flips GRAMPSWEB_TREE to TREE_MULTI so the frontend shows a
    # tree switcher; an ADMIN-role (5) user can view/manage all trees. Trees are
    # created offline via the bundled `gramps` CLI (see grampsdb dirs under dataDir).
    tree = "*";
    baseUrl = origin;
    # Redis DB 6 — 1=immich, 2=sure, 3=dawarich, 5=nextcloud are taken (4 freed by Paperless removal).
    redisUrl = "redis://${redisHost}:${toString redisPort}/6";
    secretKeyFile = "/run/agenix/gramps-web-secret";
    # Multi-tree hardening: prefix media paths by tree id so one tree's media can't
    # be reached from another (gramps-web warns loudly without this in TREE_MULTI).
    settings = {
      GRAMPSWEB_MEDIA_PREFIX_TREE = "true";
      # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix); password
      # login stays. Accounts match on the OIDC `sub` (oidc_accounts table),
      # never by name or email: link an existing account once in Settings →
      # User after a password sign-in. No OIDC_GROUP_* mapping, so SSO never
      # changes roles; a first-time SSO user is created disabled.
      GRAMPSWEB_OIDC_ENABLED = "true";
      GRAMPSWEB_OIDC_ISSUER = config.nic.sso.issuer;
      GRAMPSWEB_OIDC_CLIENT_ID = "gramps-web";
      GRAMPSWEB_OIDC_NAME = "Pocket ID";
      GRAMPSWEB_OIDC_PKCE = "true";
    };
    environmentFile = sso.envFile; # GRAMPSWEB_OIDC_CLIENT_SECRET
  };

  nic.sso.clients.gramps-web = {
    name = "Gramps Web";
    callbackUrls = [ "${origin}/api/oidc/callback/custom" ];
    launchUrl = origin;
    secretGroup = "gramps-web";
    envVar = "GRAMPSWEB_OIDC_CLIENT_SECRET";
    pkce = true;
    allowedGroups = [ "admins" ];
  };

  # gramps-web-celery reaches Redis directly; make sure it's up first. (The web
  # unit's ordering is managed by the socket-activate proxy.)
  systemd.services.gramps-web.after = [
    "redis-shared.service"
    "pocket-id-clients.service"
  ];
  systemd.services.gramps-web.wants = [
    "redis-shared.service"
    "pocket-id-clients.service"
  ];
  systemd.services.gramps-web-celery.after = [ "redis-shared.service" ];
  systemd.services.gramps-web-celery.wants = [ "redis-shared.service" ];

  # Disable Gramps Web's opt-out telemetry. Its before_request hook POSTs to a
  # Google Cloud Run endpoint inline in the gunicorn worker and lets the failure
  # escape preprocess_request — with outbound blocked here every *authenticated*
  # request 502s (login 200s, then the SPA's first authed call dies). Flask reads
  # GRAMPSWEB_-prefixed env into config, so this sets config DISABLE_TELEMETRY.
  systemd.services.gramps-web.environment.GRAMPSWEB_DISABLE_TELEMETRY = "true";
  systemd.services.gramps-web-celery.environment.GRAMPSWEB_DISABLE_TELEMETRY = "true";

  services.socketActivate.gramps-web = {
    enable = true;
    realUnit = "gramps-web.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString backendPort}";
    idleSec = 1800;
    readyProbe = {
      url = "http://127.0.0.1:${toString backendPort}/ready";
      expectStatus = 200;
      timeoutSec = 120;
    };
    workers."gramps-web-celery.service".policy = "sleepWith";
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.gramps-web = {
    backup = [ "unit" ];
    backupUnits = [ "gramps-web-backup.service" ]; # backups.nix — trees + media
    appUnits = [
      "gramps-web.service"
      "gramps-web-celery.service"
    ];

    # NOT behind the 443 path-mux: the SPA hardcodes absolute API paths and its
    # service worker needs root scope (gramps-web#531), so it keeps its own
    # Tailscale Serve port.
    public = {
      order = 220;
      port = 5050;
      backend = "http://127.0.0.1:15050";
      tile = {
        name = "Gramps Web";
        icon = "gramps.svg";
        group = "Docs & media";
        description = "Genealogy";
        # Reads the per-tree SQLite directly, summed across trees, so the daily
        # poll never wakes the service.
        stats = {
          key = "grampsweb";
          fields = [
            (tileStat "people" "People" "number")
            (tileStat "families" "Families" "number")
            (tileStat "events" "Events" "number")
          ];
        };
      };
    };
  };
}
