# hosts/rpi5/life/wakapi.nix — self-hosted WakaTime-compatible coding stats backend.
#
# Internal HTTP: 127.0.0.1:3031 (backend; wakapi binds here)
# Tailnet     : Tailscale Serve → 127.0.0.1:3030 → socket-activate proxy
#               → backend on 3031. After 600s of HTTP idleness, wakapi
#               stops and frees ~13 MB; next IDE heartbeat wakes it.
# Storage     : SQLite at /var/lib/wakapi/wakapi.db (DynamicUser → /var/lib/private/wakapi).
# Daily backup at 03:45 → /mnt/data/backups/wakapi/ (picked up by storj-backup).
{
  config,
  pkgs,
  lib,
  tailnetFqdn,
  ...
}:
let
  wakapiSsoEnv = pkgs.writeShellScript "wakapi-sso-env" ''
    umask 077
    out=/run/wakapi/sso.env # the module's RuntimeDirectory
    : > "$out"
    [ -e ${ssoOff} ] && exit 0
    secret=$(cat ${config.nic.sso.clients.wakapi.envFile} 2>/dev/null) || exit 0
    ${pkgs.curl}/bin/curl -fsS --max-time 5 -o /dev/null \
      ${config.nic.sso.issuer}/.well-known/openid-configuration || exit 0
    {
      echo WAKAPI_OIDC_PROVIDERS_0_NAME=pocketid
      echo "WAKAPI_OIDC_PROVIDERS_0_DISPLAY_NAME=Pocket ID"
      echo WAKAPI_OIDC_PROVIDERS_0_CLIENT_ID=wakapi
      echo WAKAPI_OIDC_PROVIDERS_0_ENDPOINT=${config.nic.sso.issuer}
      echo "$secret"
    } > "$out"
  '';
  # Outside /run/wakapi: the RuntimeDirectory is wiped on stop.
  ssoOff = "/run/wakapi-sso-off";
  # A failed exit (e.g. OIDC discovery) makes the next start password-only; a
  # clean stop (idle sleep, restart) lets the next start try SSO again.
  wakapiSsoResult = pkgs.writeShellScript "wakapi-sso-result" ''
    if [ "$SERVICE_RESULT" = success ]; then rm -f ${ssoOff}; else touch ${ssoOff}; fi
  '';
  # Heartbeats keep Wakapi awake for hours, so a start without SSO (and with
  # local auth disabled, without any web login) could last all day. Every
  # 5 min: if it runs without the provider and the issuer answers again,
  # restart it once. A clean restart clears ssoOff and re-probes.
  wakapiSsoHeal = pkgs.writeShellScript "wakapi-sso-heal" ''
    systemctl -q is-active wakapi.service || exit 0
    grep -q '^WAKAPI_OIDC_PROVIDERS_0_NAME=' /run/wakapi/sso.env 2>/dev/null && exit 0
    ${pkgs.curl}/bin/curl -fsS --max-time 5 -o /dev/null \
      ${config.nic.sso.issuer}/.well-known/openid-configuration || exit 0
    rm -f ${ssoOff}
    echo "wakapi-sso-heal: issuer back, restarting wakapi for SSO"
    systemctl restart wakapi.service
  '';
  externalPort = 3030;
  backendPort = 3031;
in
{
  services.wakapi = {
    enable = true;
    # WAKAPI_PASSWORD_SALT and WAKAPI_MAIL_SMTP_PASS (Proton Bridge token),
    # see secrets.nix → wakapi-password-salt / wakapi-smtp-env.
    environmentFiles = [
      "/run/agenix/wakapi-password-salt"
      "/run/agenix/wakapi-smtp-env"
    ];
    settings = {
      server = {
        listen_ipv4 = "127.0.0.1";
        port = backendPort;
        public_url = "https://${tailnetFqdn}:${toString externalPort}";
      };
      db = {
        dialect = "sqlite3";
        name = "wakapi.db";
      };
      security = {
        allow_signup = false;
        oidc_allow_signup = false;
        # SSO only: password login refused, /login goes to Pocket ID. API-key
        # heartbeats are unaffected. While Pocket ID is down (sso-off below)
        # nobody can open the web UI; heartbeats keep landing.
        disable_local_auth = true;
        insecure_cookies = false;
      };
      # Disable wakapi's built-in scheduled wakatime.com importer.
      # Why: wakatime.com warned us twice (2026-05-18, 2026-05-19) about the daily
      # POST to /api/v1/users/current/data_dumps that the binary fires at 04:15
      # whenever a user has a wakatime_api_key saved. The user-account key was
      # also cleared, but this disables the scheduler at the source.
      app = {
        import_enabled = false;
        # Accept heartbeats older than the 168h default. The wakatime-cli
        # [api_urls] fan-out (see home/wakatime.nix) replays a client's offline
        # queue to wakapi too; after any offline stretch those heartbeats are
        # >7d old and would 400 on wakapi's default Timely gate, then re-queue
        # on the client forever. A generous window lets the backlog drain (and
        # wakapi hash-dedups, so replays are harmless). NOT an import knob.
        heartbeat_max_age = "8760h"; # 1 year
      };
      mail = {
        enabled = true;
        provider = "smtp";
        sender = "Wakapi <nsimon@protonmail.com>";
        smtp = {
          host = "127.0.0.1";
          port = 1025;
          username = "nsimon@protonmail.com";
          # password injected via EnvironmentFile (WAKAPI_MAIL_SMTP_PASS).
          tls = false; # hydroxide bridge is plaintext on localhost
        };
      };
    };
  };

  # Wait for hydroxide before starting wakapi so SMTP is reachable.
  systemd.services.wakapi = {
    after = [
      "hydroxide.service"
      "pocket-id-clients.service"
    ];
    wants = [
      "hydroxide.service"
      "pocket-id-clients.service"
    ];
    # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix). Wakapi runs
    # OIDC discovery at startup and exits fatally if it fails, so the provider
    # is only handed over when the issuer answers: the root pre-start writes
    # the WAKAPI_OIDC_PROVIDERS_0_* env, otherwise an empty file and Wakapi
    # starts password-only. If discovery still fails (Pocket ID dropped after
    # the probe), the failed exit sets ssoOff and the restart is password-only;
    # without it the socket re-triggers until trigger-limit-hit and :3030 stays
    # down. The next clean stop (idle sleep) clears it, so SSO is back on the
    # following wake. Wakapi matches on provider + sub only: an existing
    # account is linked once by hand (users.auth_type/sub).
    serviceConfig = {
      ExecStartPre = [ "+${wakapiSsoEnv}" ];
      ExecStopPost = [ "+${wakapiSsoResult}" ];
      RestartSec = "5s";
      EnvironmentFile = [ "-/run/wakapi/sso.env" ];
    };
  };

  systemd.services.wakapi-sso-heal = {
    description = "Restart Wakapi for SSO once Pocket ID is back";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = wakapiSsoHeal;
    };
  };
  systemd.timers.wakapi-sso-heal = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "5min";
    };
  };

  nic.sso.clients.wakapi = {
    name = "Wakapi";
    callbackUrls = [ "https://${tailnetFqdn}:${toString externalPort}/oidc/pocketid/callback" ];
    launchUrl = "https://${tailnetFqdn}:${toString externalPort}";
    secretGroup = "root"; # DynamicUser: systemd reads envFile as root
    envVar = "WAKAPI_OIDC_PROVIDERS_0_CLIENT_SECRET";
  };

  # PrivateUsers (nixpkgs default) needs user namespaces — unsupported on RPi5.
  systemd.services.wakapi.serviceConfig.PrivateUsers = lib.mkForce false;

  # ── Socket-activated idle sleep (hosts/rpi5/lib/socket-activate.nix) ────────
  # IDE heartbeats are fire-and-forget POSTs; first one after sleep will be
  # slow then the wakapi binary stays warm for the editing session.
  #
  # readyProbe is required: wakapi runs DB migrations on startup (~1s on
  # a warm SQLite cache) before binding the listen socket. Without the
  # probe, the proxy races the listen() and the first heartbeat fails.
  services.socketActivate.wakapi = {
    enable = true;
    realUnit = "wakapi.service";
    listen = [ "127.0.0.1:${toString externalPort}" ];
    backend = "127.0.0.1:${toString backendPort}";
    idleSec = 600;
    readyProbe = {
      url = "http://127.0.0.1:${toString backendPort}/api/health";
      expectStatus = 200;
      timeoutSec = 30;
    };
  };

  # ── Daily SQLite backup → /mnt/data/backups/wakapi ──
  systemd.tmpfiles.rules = [
    "d /mnt/data/backups/wakapi 0750 root root -"
  ];

  systemd.services.wakapi-backup = {
    description = "Wakapi SQLite database backup";
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      ${pkgs.sqlite}/bin/sqlite3 /var/lib/wakapi/wakapi.db \
        ".backup '/mnt/data/backups/wakapi/wakapi-$STAMP.db'"
      ${pkgs.findutils}/bin/find /mnt/data/backups/wakapi -name "wakapi-*.db*" -mtime +7 -delete
    '';
  };

  systemd.timers.wakapi-backup = {
    description = "Daily Wakapi backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:45:00";
      Persistent = true;
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.wakapi = {
    backup = [ "unit" ];
    backupUnits = [ "wakapi-backup.service" ]; # declared just above
    appUnits = [ "wakapi.service" ];

    public = {
      order = 190;
      port = 3030;
      backend = "http://127.0.0.1:3030";
      tile = {
        name = "Wakapi";
        icon = "wakatime.svg";
        group = "Dev & AI";
        description = "Coding stats (WakaTime-compatible)";
        # Coding hours, from wakapi's own `durations` table — heartbeat/language/user
        # row counts said nothing about how much was actually coded.
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/wakapi";
          refreshInterval = 3600000;
          mappings = [
            {
              field = "today";
              label = "Today";
              format = "float";
              suffix = "h";
            }
            {
              field = "last_30d";
              label = "30 days";
              format = "float";
              suffix = "h";
            }
            {
              field = "total";
              label = "All time";
              format = "float";
              suffix = "h";
            }
          ];
        };
      };
    };
  };
}
