{
  config,
  pkgs,
  lib,
  telegramChatId,
  tailnetFqdn,
  ...
}:
let
  beszelHubPort = 8090;
  # Root pre-start: (re)writes the Pocket ID provider into PocketBase's users
  # collection. readfile() keeps the secret off the command line.
  beszelSsoProvider =
    let
      issuer = config.nic.sso.issuer;
      secretFile = config.nic.sso.clients.beszel.secretFile;
      sql = pkgs.writeText "beszel-sso.sql" ''
        UPDATE _collections SET options = json_set(options, '$.oauth2', json_object(
          'enabled', json('true'),
          'mappedFields', json_extract(options, '$.oauth2.mappedFields'),
          'providers', json_array(json_object(
            'name', 'oidc',
            'displayName', 'Pocket ID',
            'clientId', 'beszel',
            'clientSecret', trim(CAST(readfile('${secretFile}') AS TEXT), char(10, 13, 32)),
            'authURL', '${issuer}/authorize',
            'tokenURL', '${issuer}/api/oidc/token',
            'userInfoURL', '${issuer}/api/oidc/userinfo',
            'pkce', json('true'),
            'extra', json('null')))))
        WHERE name = 'users';
      '';
    in
    pkgs.writeShellScript "beszel-sso-provider" ''
      db=/var/lib/private/beszel-hub/beszel_data/data.db
      [ -s ${secretFile} ] && [ -f "$db" ] || exit 0
      ${pkgs.sqlite}/bin/sqlite3 "$db" < ${sql}
    '';
  beszelAgentPort = 45876;
  # /dev/sda — Hitachi HDD over USB-SATA bridge → SAT translation
  # /dev/sdb — HP SSD EX900 (NVMe) in Realtek USB-NVMe enclosure → sntrealtek
  smartDevices = "/dev/sda:sat,/dev/sdb:sntrealtek";
  loadAlert = {
    value = 14;
    min = 15;
  };

  # Self-updating Telegram alerter. Usage:
  #   printf '%s' "$body" | ''${telegramAlert} <state-key> "<title>"
  # An empty body means "cleared". See shared/notify.nix for the seam and
  # hosts/rpi5/scripts/telegram-alert.sh for the send-once / edit-in-place / resolve
  # behaviour.
  telegramAlert = (import ../../../shared/notify.nix { inherit pkgs; }).alert {
    tokenFile = config.age.secrets.telegram-bot-token.path;
    chatId = telegramChatId;
  };
in
{
  # ── Beszel Hub ───────────────────────────────────────────────────────────────
  systemd.services.beszel-hub = {
    description = "Beszel monitoring hub";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "pocket-id-clients.service"
    ];
    wants = [
      "network-online.target"
      "pocket-id-clients.service"
    ];
    serviceConfig = {
      ExecStart = "${pkgs.beszel}/bin/beszel-hub serve --http 127.0.0.1:${toString beszelHubPort}";
      DynamicUser = true;
      StateDirectory = "beszel-hub";
      WorkingDirectory = "/var/lib/beszel-hub";
      Restart = "on-failure";
      RestartSec = "5s";
      Environment = [ "GOMAXPROCS=2" ];
      ExecStartPre = [ "+${beszelSsoProvider}" ];
    };
  };

  # Pocket ID login (hosts/rpi5/security/pocket-id.nix). PocketBase keeps OAuth2
  # providers in the users collection, not in env, so the pre-start writes them
  # there while the hub is down. Accounts link by verified email. Password login
  # stays: beszel-smart-refresh signs in with a password, and the superuser
  # login at /_/ is the way back in.
  nic.sso.clients.beszel = {
    name = "Beszel";
    callbackUrls = [ "https://${tailnetFqdn}:3000/api/oauth2-redirect" ];
    launchUrl = "https://${tailnetFqdn}:3000";
    pkce = true;
    secretGroup = "root"; # read by the root pre-start
  };

  # ── Beszel Agent ─────────────────────────────────────────────────────────────
  systemd.services.beszel-agent = {
    description = "Beszel monitoring agent";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "beszel-hub.service"
    ];
    wants = [ "network-online.target" ];
    # smartctl on PATH so Beszel can collect SMART data from /dev/sda + /dev/sdb.
    path = [ pkgs.smartmontools ];
    unitConfig.ConditionPathExists = "/var/lib/beszel-hub/agent.env";
    serviceConfig = {
      ExecStart = "${pkgs.beszel}/bin/beszel-agent";
      DynamicUser = true;
      EnvironmentFile = "/var/lib/beszel-hub/agent.env";
      Restart = "on-failure";
      RestartSec = "10s";
      Environment = [
        "PORT=${toString beszelAgentPort}"
        "FILESYSTEM=/dev/sdb1,/dev/sdb2,/dev/sda1"
        "BESZEL_AGENT_PRIMARY_SENSOR=cpu_thermal"
        # Pinned SMART devices (smartctl --scan confirms these types).
        "SMART_DEVICES=${smartDevices}"
        "SMART_INTERVAL=1h"
      ];
      ProtectProc = "default";
      # SMART access: CAP_SYS_RAWIO for SG_IO ioctls (SATA), CAP_SYS_ADMIN for
      # NVMe admin passthrough (none present today but cheap to have).
      # Ambient caps required because DynamicUser=true means beszel-agent runs
      # as an unprivileged user; bounding-set alone would be insufficient.
      AmbientCapabilities = [
        "CAP_SYS_RAWIO"
        "CAP_SYS_ADMIN"
      ];
      CapabilityBoundingSet = [
        "CAP_SYS_RAWIO"
        "CAP_SYS_ADMIN"
      ];
      # Allow read access to the raw block devices.
      DeviceAllow = [
        "/dev/sda r"
        "/dev/sdb r"
      ];
      SupplementaryGroups = [ "disk" ];
    };
  };

  # ── Alert: systemd failed units ──────────────────────────────────────────────
  systemd.services.systemd-failed-alert = {
    description = "Alert on failed systemd units";
    # One message a day: units that flap (fail, recover 10 min later) used to
    # post a new message per flap, ~15 a day on 2026-12-08.
    environment.ALERT_PER_DAY = "1";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "systemd-failed-alert";
          runtimeInputs = [
            pkgs.systemd
            pkgs.coreutils
            pkgs.gawk
          ];
          text = ''
            TELEGRAM_ALERT=${telegramAlert}
          ''
          + builtins.readFile ../scripts/systemd-failed-alert.sh;
        }
      );
    };
  };
  systemd.timers.systemd-failed-alert = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2m";
      OnUnitActiveSec = "2m";
    };
  };

  # ── Alert: earlyoom kills ────────────────────────────────────────────────────
  # One silent message per memory-pressure episode; pings only when a victim's
  # unit stays down or kills pile up. See nicos_scripts/monitoring/earlyoom_alert.py.
  systemd.services.earlyoom-alert = {
    description = "Report earlyoom kills";
    environment = {
      TELEGRAM_TOKEN_FILE = config.age.secrets.telegram-bot-token.path;
      TELEGRAM_CHAT_ID = toString telegramChatId;
      JOURNALCTL_BIN = "${pkgs.systemd}/bin/journalctl";
      SYSTEMCTL_BIN = "${pkgs.systemd}/bin/systemctl";
    };
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "earlyoom-alert";
      ExecStart = "${pkgs.nicos-scripts}/bin/earlyoom-alert";
    };
  };
  systemd.timers.earlyoom-alert = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2m";
      OnUnitActiveSec = "2m";
    };
  };

  # ── Alert: disk health ───────────────────────────────────────────────────────
  systemd.services.disk-health-alert = {
    description = "Alert on read-only filesystems, ext4 errors and failing SMART counters";
    serviceConfig = {
      Type = "oneshot";
      Environment = [ "SMART_DEVICES=${smartDevices}" ];
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "disk-health-alert";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gawk
            pkgs.jq
            pkgs.smartmontools
          ];
          text = ''
            TELEGRAM_ALERT=${telegramAlert}
          ''
          + builtins.readFile ../scripts/disk-health-alert.sh;
        }
      );
    };
  };
  systemd.timers.disk-health-alert = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5m";
      OnUnitActiveSec = "5m";
    };
  };

  # ── Alert: security drift outside the Nix config ────────────────────────────
  # Hand-placed authorized_keys, manual funnels, SSH from outside the LAN/tailnet.
  # Eval-time rules are in security-policy.nix; logic in nicos_scripts/security/drift.py.
  systemd.services.security-drift-alert = {
    description = "Alert on security state the Nix config cannot see";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "security-drift-alert";
          text = ''
            BODY=$(${pkgs.nicos-scripts}/bin/security-drift || true)
            [ -n "$BODY" ] && BODY="<code>$BODY</code>"
            printf '%s' "$BODY" | ${telegramAlert} security-drift "Security drift on rpi5"
          '';
        }
      );
    };
    # `environment`, not serviceConfig.Environment: the latter is written unquoted,
    # so systemd split the space-separated lists and kept only their first word.
    environment = {
      SSH_USERS = toString (lib.attrNames config.users.users);
      FUNNEL_PORTS = toString (map (e: e.port) (lib.filter (e: e.funnel) config.nic.publicEntries));
      # Keys reviewed and kept in a user's own ~/.ssh/authorized_keys, by fingerprint.
      ALLOWED_KEY_FINGERPRINTS = "";
      TAILSCALE_BIN = "${config.services.tailscale.package}/bin/tailscale";
      JOURNALCTL_BIN = "${config.systemd.package}/bin/journalctl";
      SSH_KEYGEN_BIN = "${config.programs.ssh.package}/bin/ssh-keygen";
      IP_BIN = "${pkgs.iproute2}/bin/ip";
    };
  };
  systemd.timers.security-drift-alert = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10m";
      OnUnitActiveSec = "1d";
    };
  };

  # ── Beszel SMART refresh (workaround for henrygd/beszel#1800) ───────────────
  # TODO(beszel#1800): DELETE THIS WHOLE BLOCK (service + timer) once Beszel
  #   0.19.0+ with a verified fix lands in nixpkgs and a natural background
  #   SMART fetch is observed in the hub _logs. Issue:
  #   https://github.com/henrygd/beszel/issues/1800
  #
  # Beszel 0.18.x's background SMART fetcher in update() doesn't reliably fire
  # on SMART_INTERVAL — data.Details.SmartInterval isn't transmitted over SSH
  # correctly, the hub falls back to a 1h default + cooldown that effectively
  # blocks subsequent fetches. The manual refresh endpoint bypasses the
  # cooldown and reliably populates `smart_devices`.
  #
  # IMPORTANT: `POST /api/beszel/smart/refresh` requires a regular `users`
  # token, not a `_superusers` token — the handler calls `system.HasUser(auth.Id)`
  # against the system's `users` field, which contains user IDs from the `users`
  # collection. A superuser ID is not in that field, so the handler returns 404
  # ("The requested resource wasn't found"). Workaround: auth as superuser, then
  # use PocketBase's impersonate endpoint to mint a token for the first regular
  # user that actually owns the systems.
  systemd.services.beszel-smart-refresh = {
    description = "Refresh Beszel SMART data for all systems (workaround for beszel#1800)";
    after = [ "beszel-hub.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "beszel-smart-refresh" ''
        set -eu
        CURL="${pkgs.curl}/bin/curl"
        JQ="${pkgs.jq}/bin/jq"
        HUB=http://127.0.0.1:${toString beszelHubPort}

        SU_TOKEN=$($CURL -sf -X POST "$HUB/api/collections/_superusers/auth-with-password" \
          -H 'Content-Type: application/json' \
          -d '{"identity":"homepage@nic-os.local","password":"homepage-widget-pass"}' \
          | $JQ -r .token)

        # Disable PocketBase's built-in "new login location" email alert on the
        # _superusers collection. Otherwise our hourly login triggers a sendmail
        # call that fails (no MTA configured) and logs a recordAuthResponse
        # error each run. Idempotent — safe to run every tick.
        $CURL -sf -X PATCH "$HUB/api/collections/_superusers" \
          -H "Authorization: $SU_TOKEN" -H 'Content-Type: application/json' \
          -d '{"authAlert":{"enabled":false}}' > /dev/null \
          && echo "authAlert disabled on _superusers" \
          || echo "WARN: failed to disable authAlert" >&2

        # Pin the LoadAvg15 alert (it lives in the hub DB). At value=10/min=10 it
        # fired 28× in 12 days, alert + resolved each: build spikes peaking at
        # 11-12 on 4 cores. Memory thrash is earlyoom-alert's job.
        want='{"value":${toString loadAlert.value},"min":${toString loadAlert.min}}'
        for id in $($CURL -sf -G -H "Authorization: $SU_TOKEN" "$HUB/api/collections/alerts/records" \
            --data-urlencode "filter=(name='LoadAvg15')" --data-urlencode "fields=id,value,min" \
            | $JQ -r --argjson w "$want" '.items[] | select(.value != $w.value or .min != $w.min) | .id'); do
          $CURL -sf -X PATCH -H "Authorization: $SU_TOKEN" -H 'Content-Type: application/json' \
            -d "$want" "$HUB/api/collections/alerts/records/$id" > /dev/null \
            && echo "LoadAvg15 alert $id pinned to $want" \
            || echo "WARN: failed to pin LoadAvg15 alert $id" >&2
        done

        # Pick the first regular user and impersonate them so the refresh
        # handler's HasUser check passes (see comment block above).
        USER_ID=$($CURL -sf -H "Authorization: $SU_TOKEN" \
          "$HUB/api/collections/users/records?perPage=1&fields=id" \
          | $JQ -r '.items[0].id // empty')
        if [ -z "$USER_ID" ]; then
          echo "ERROR: no regular user found in users collection — cannot refresh SMART" >&2
          exit 1
        fi
        USER_TOKEN=$($CURL -sf -X POST -H "Authorization: $SU_TOKEN" \
          -H 'Content-Type: application/json' -d '{"duration":3600}' \
          "$HUB/api/collections/users/impersonate/$USER_ID" \
          | $JQ -r .token)

        # Iterate over every registered system and kick its manual SMART refresh.
        SYSTEMS=$($CURL -sf -H "Authorization: $SU_TOKEN" \
          "$HUB/api/collections/systems/records?perPage=100&fields=id,name,status" \
          | $JQ -r '.items[] | select(.status=="up") | .id')

        for id in $SYSTEMS; do
          $CURL -sf -X POST -H "Authorization: $USER_TOKEN" \
            "$HUB/api/beszel/smart/refresh?system=$id" > /dev/null \
            && echo "refreshed SMART for system=$id" \
            || echo "WARN: refresh failed for system=$id" >&2
        done
      '';
    };
  };
  systemd.timers.beszel-smart-refresh = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Wait 3m after boot so beszel-hub has time to accept the initial SSH
      # handshake from beszel-agent and populate the systems list.
      OnBootSec = "3m";
      OnUnitActiveSec = "1h";
      Persistent = true;
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  # Beszel's public face lived in services-registry.nix while its state never
  # answered the backup question at all — this closes both.
  nic.services.beszel = {
    backup = [ "none" ];
    backupNote =
      "monitoring history only. The PocketBase DB sits under "
      + "/var/lib/private/beszel-hub (DynamicUser + StateDirectory), outside "
      + "restic's /mnt/data scope, and is deliberately not dumped: a fresh hub "
      + "re-registers the agent and starts collecting again.";

    public = {
      order = 140;
      port = 3000;
      backend = "http://127.0.0.1:${toString beszelHubPort}";
      tile = {
        name = "Beszel";
        icon = "beszel.svg";
        group = "Home & system";
        description = "System monitoring";
        # Was the native `beszel` widget, which needed a Beszel superuser password
        # in plaintext in the registry (and could only render two stats without
        # pinning the tile to one systemId). The aggregator reads Beszel's
        # PocketBase SQLite read-only instead — the homepage@nic-os.local
        # superuser created above is no longer used by this tile.
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/beszel";
          refreshInterval = 3600000;
          # `Systems` was a 2 fixed by the fleet being rpi5 + beast, so it went in
          # favour of the hottest the CPU has been in 24h. Beszel samples
          # cpu_thermal every minute already and the dashboard never showed it,
          # which on a Pi 5 whose documented failure mode is thermal throttling
          # into an OOM/watchdog reset is the wrong thing to omit. `Up` still
          # carries the fleet size implicitly — it reads 1 whenever beast is
          # suspended, which is normal and most of the time.
          mappings = [
            {
              field = "up";
              label = "Up";
              format = "number";
            }
            {
              field = "alerts";
              label = "Alerts";
              format = "number";
            }
            # float + suffix, not `number`: this carries a decimal (56.0 °C) and
            # `number` would drop it — same reason freereps' km/kg are floats.
            {
              field = "peak_temp";
              label = "Peak 24h";
              format = "float";
              suffix = " °C";
            }
          ];
        };
      };
    };
  };

  # ── Healthchecks.io heartbeat ────────────────────────────────────────────────
  # The only alarm that fires when the Pi or its network is down: Healthchecks
  # alerts on its own when pings stop. `/` answering at all (301 → /nextcloud/)
  # proves the front proxy is up; an HTTP error pings /fail at once.
  systemd.services.healthchecks-heartbeat = {
    description = "Server heartbeat → Healthchecks.io";
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      LoadCredential = "ping:${config.age.secrets.rpi5-healthcheck.path}";
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "healthchecks-heartbeat";
          runtimeInputs = [ pkgs.curl ];
          text = ''
            ping=$(cat "$CREDENTIALS_DIRECTORY/ping")
            code=$(curl -s -m 30 -o /dev/null -w '%{http_code}' https://${tailnetFqdn}/ || true)
            if [ "$code" = 000 ] || [ "$code" -ge 400 ]; then ping="$ping/fail"; fi
            curl -fsS -m 30 --retry 3 --data-raw "GET / → $code" "$ping" >/dev/null
          '';
        }
      );
    };
  };
  systemd.timers.healthchecks-heartbeat = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:0/5";
  };
}
