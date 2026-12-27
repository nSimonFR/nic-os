{
  config,
  pkgs,
  inputs,
  ...
}:
let
  # pkgs.home-assistant and pkgs.buildHomeAssistantComponent are both overridden
  # in overlays.nix to use the dedicated nixpkgs-hass input, keeping HA current
  # and preventing the "cannot downgrade" startup failure when the data dir was
  # written by a newer release than the binary.
  #
  # The two custom components take HA's own python set so their deps match the
  # ABI of the HA binary — hence the explicit python3Packages argument.
  haPython = config.services.home-assistant.package.python3Packages;
  haVoltalis = pkgs.callPackage ../../../pkgs/home-assistant/ha-voltalis.nix {
    python3Packages = haPython;
  };
  haLinky = pkgs.callPackage ../../../pkgs/home-assistant/ha-linky.nix { };
  # Primeo Base kWh price, TTC, 2025-06..2026-11 (fitted on 18 bills; contract says 0.1936). Excludes the
  # ~15 EUR/month subscription, which the Energy dashboard adds as cost_adjustment_day (0.498).
  linkyKwhPrice = 0.191;

  # Pocket ID login (hass-oidc-auth), from HA's own tree for the same ABI.
  # Configured in YAML (oidcInclude below), not the UI: public client
  # `home-assistant` with PKCE. Local login stays as the fallback.
  # `features.require_existing_user` (upstream since 1.3.0) refuses a login that
  # matches no existing HA user; without it a fresh account would be created (an
  # admin one, for the Pocket ID `admins` group) when `ha_username` is missing or
  # wrong. It replaced our local patch.
  haAuthOidc = pkgs.hassPkgs.home-assistant-custom-components.auth_oidc;

  # Lovelace registration block appended once to the (otherwise unmanaged)
  # configuration.yaml. Kept as a writeText file so the activation script can
  # `cat` it in verbatim — avoids heredoc/Nix-interpolation quoting pitfalls.
  lovelaceInclude = pkgs.writeText "nic-os-lovelace.yaml" ''

    # nic-os-managed: lovelace-dashboards
    lovelace:
      dashboards:
        mine-dashboard:
          mode: yaml
          title: Mine
          icon: mdi:account
          show_in_sidebar: true
          filename: dashboards/mine.yaml
  '';

  # Repo-owned automations sit beside the UI's automations.yaml, read-only in the
  # editor. An id must not also exist in automations.yaml.
  automationsInclude = pkgs.writeText "nic-os-automations.yaml" ''

    # nic-os-managed: automations
    automation nic-os: !include_dir_merge_list automations-nic-os
  '';

  helpersInclude = pkgs.writeText "nic-os-helpers.yaml" ''

    # nic-os-managed: helpers
    input_datetime: !include helpers-nic-os/input_datetime.yaml
  '';

  # Second helpers block, kept apart so the already-deployed `helpers` marker above
  # stays valid: apartment mode, heating gate and the health alert's memory.
  helpersApartmentInclude = pkgs.writeText "nic-os-helpers-apartment.yaml" ''

    # nic-os-managed: helpers-apartment
    input_select: !include helpers-nic-os/input_select.yaml
    input_boolean: !include helpers-nic-os/input_boolean.yaml
    input_text: !include helpers-nic-os/input_text.yaml
  '';

  # Third helpers block (same reason): the Voltalis setpoints of apartment-heating.yaml.
  helpersTemperatureInclude = pkgs.writeText "nic-os-helpers-temperature.yaml" ''

    # nic-os-managed: helpers-temperature
    input_number: !include helpers-nic-os/input_number.yaml
  '';

  # Intratone's per-step INFO lines (ring, INVITE, 200 OK, open-door timing) are
  # how a slow door open is diagnosed; HA's default level drops them.
  loggerInclude = pkgs.writeText "nic-os-logger.yaml" ''

    # nic-os-managed: logger
    logger:
      default: warning
      logs:
        custom_components.intratone: info
  '';

  # Drops the migrated `http:` mapping: its indented settings go, top-level
  # comments (e.g. the next block's marker) are kept, and the skip ends at the
  # next top-level key.
  httpStrip = pkgs.writeText "nic-os-hass-http-strip.awk" ''
    /^http:/ { skip = 1; next }
    skip && /^#/ { print; next }
    skip && /^[^[:space:]]/ { skip = 0 }
    !skip
  '';

  # Drops the previous managed auth_oidc block (marker, key, indented lines and
  # the blank lines before the marker) so the current one can be appended.
  oidcStrip = pkgs.writeText "nic-os-auth-oidc-strip.awk" ''
    /^[[:space:]]*$/ { if (!skip) blank = blank $0 "\n"; next }
    /^# nic-os-managed: auth_oidc$/ { skip = 1; blank = ""; next }
    skip && /^auth_oidc:/ { next }
    skip && /^[^[:space:]]/ { skip = 0 }
    skip { next }
    { printf "%s", blank; blank = ""; print }
  '';

  # Pocket ID only lets the `admins` group into this client, and its groups claim
  # carries `admins`, which auth_oidc maps to the HA admin role. User linking
  # attaches a login to the local HA user whose username equals the
  # `ha_username` custom claim, set per user in the Pocket ID admin UI (Nico's HA
  # username differs from his Pocket ID one). The claim only matters for the
  # first login: it links the Pocket ID subject to that HA user, and later logins
  # are matched by subject (the stable OIDC identity), with or without the claim.
  # A first login without a matching claim is refused (require_existing_user).
  oidcInclude = pkgs.writeText "nic-os-auth-oidc.yaml" ''

    # nic-os-managed: auth_oidc
    auth_oidc:
      client_id: home-assistant
      discovery_url: ${config.nic.sso.issuer}/.well-known/openid-configuration
      display_name: Pocket ID
      features:
        automatic_user_linking: true
        require_existing_user: true
        automatic_person_creation: false
      claims:
        username: ha_username
  '';
in
{
  imports = [ ./matter-thread.nix ];

  # ── Native Home Assistant service ─────────────────────────────────────
  # Replaces the previous ghcr.io/home-assistant/home-assistant Docker container.
  # configDir defaults to /var/lib/hass — matches the existing Docker volume.
  # configuration.yaml is left unmanaged (no `config` attr) so HA can edit it.
  services.home-assistant = {
    enable = true;
    # null = leave configuration.yaml unmanaged; HA (and the user) owns it directly
    config = null;
    customComponents = [
      haVoltalis
      haAuthOidc
    ];
    # Intratone (door + doorbell) runs from a plain folder, custom_components/intratone,
    # that the module leaves alone (it only replaces /nix/store symlinks). Upstream
    # GuiHash/ha-intratone was taken offline in 2026-11 at the manufacturer's request,
    # so its source can't be fetched any more; v0.9.3 is kept in a private repo
    # (nSimonFR/ha-intratone), restore from there. Only its Python deps stay here.
    extraPackages = ps: [
      # firebase-messaging slices "dh="/"salt=" off the headers, so a sender
      # adding parameters breaks decryption. The exception skips the ack, FCM
      # redelivers the message on every reconnect and rings never arrive.
      (ps.firebase-messaging.overridePythonAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ./firebase-messaging-ece-headers.patch ];
      }))
      ps.voip-utils
    ];
    extraComponents = [
      # Already in the module's aarch64 defaults: default_config, met, esphome, rpi_power
      "homekit" # HomeKit bridge — uses zeroconf/mDNS
      # Components whose Python deps were absent, causing default_config cascade failure:
      "conversation" # hassil — also required by mobile_app
      "dhcp" # aiodhcpwatcher
      "ssdp" # async_upnp_client
      "tts" # mutagen
      "stream" # av (PyAV)
      "usb" # aiousbwatcher (required by default_config → bluetooth)
      # Configured integrations that also had missing deps:
      "met" # metno
      "go2rtc" # go2rtc_client
      "sfr_box" # sfrbox_api
      "mobile_app"
      "google_translate" # gtts
      "prometheus" # prometheus_client — configuration.yaml has `prometheus:`
      # Installs python-telegram-bot so the telegram_bot config-flow handler
      # loads in the UI. Configuration itself is done via Settings → Devices &
      # Services (YAML setup was removed in HA 2025.7).
      "telegram_bot"
      # /api/mcp, aggregated by Aperture (agents/aperture-sync.nix). The config entry
      # is added once in the UI (Devices & services → Model Context Protocol Server).
      "mcp_server"
      # Webhook for `findmy push` (hosts/rpi5/life/findmy.nix); entry added once via the UI/API.
      "owntracks"
    ];
  };

  # One-shot migration: chown /var/lib/hass from the Docker-era owner to hass.
  # Safe to leave in place — idempotent after the first rebuild.
  system.activationScripts.hassMigrateOwnership.text = ''
    if [ -d /var/lib/hass ]; then
      chown -R hass:hass /var/lib/hass
    fi
  '';

  # Ensure editor-created automations saved to automations.yaml are actually
  # loaded by Home Assistant. Existing user configuration is preserved; we only
  # append the include if it is missing.
  system.activationScripts.hassEnsureAutomationInclude.text = ''
    # Subshell: every snippet shares one shell, so an exit would end the activation.
    (
    if [ ! -d /var/lib/hass ]; then
      exit 0
    fi

    if [ ! -e /var/lib/hass/configuration.yaml ]; then
      cat > /var/lib/hass/configuration.yaml <<'EOF'
    automation: !include automations.yaml
    EOF
    elif ! grep -Eq '^[[:space:]]*automation:[[:space:]]*!include[[:space:]]+automations\.yaml([[:space:]]|$)' /var/lib/hass/configuration.yaml; then
      printf '\nautomation: !include automations.yaml\n' >> /var/lib/hass/configuration.yaml
    fi

    if [ ! -e /var/lib/hass/automations.yaml ]; then
      : > /var/lib/hass/automations.yaml
    fi

    chown hass:hass /var/lib/hass/configuration.yaml /var/lib/hass/automations.yaml
    )
  '';

  system.activationScripts.hassVersionedDashboards.deps = [ "agenix" ]; # linky-prm

  # Versioned "Mine" dashboard: load the repo-tracked YAML dashboard in YAML
  # mode. The dashboard file is symlinked into the config dir at a stable path
  # so the store hash can change on rebuild without editing configuration.yaml,
  # and the lovelace registration is injected once (marker-guarded, same idiom
  # as the automation include above). configuration.yaml stays otherwise
  # unmanaged — if the user has already added a `lovelace:` key by hand we skip
  # rather than create a duplicate mapping key.
  system.activationScripts.hassVersionedDashboards.text = ''
    (
    if [ ! -d /var/lib/hass ]; then
      exit 0
    fi

    install -d -o hass -g hass /var/lib/hass/dashboards
    # Rendered, not symlinked: the Linky statistic id holds the meter number.
    # A symlink left by an older generation is replaced by the rename.
    install -m 0640 -o hass -g hass /dev/null /var/lib/hass/dashboards/.mine.yaml.tmp
    ${pkgs.gnused}/bin/sed "s/@LINKY_PRM@/$(cat /run/agenix/linky-prm)/" ${./dashboards/mine.yaml} \
      > /var/lib/hass/dashboards/.mine.yaml.tmp
    mv -f /var/lib/hass/dashboards/.mine.yaml.tmp /var/lib/hass/dashboards/mine.yaml

    cfg=/var/lib/hass/configuration.yaml
    if [ -e "$cfg" ] && ! grep -q 'nic-os-managed: lovelace-dashboards' "$cfg"; then
      if grep -Eq '^[[:space:]]*lovelace:' "$cfg"; then
        echo "hass: existing 'lovelace:' key in configuration.yaml; skipping managed dashboard block" >&2
      else
        cat ${lovelaceInclude} >> "$cfg"
        chown hass:hass "$cfg"
      fi
    fi

    ln -fns ${./automations} /var/lib/hass/automations-nic-os
    if [ -e "$cfg" ] && ! grep -q 'nic-os-managed: automations' "$cfg"; then
      cat ${automationsInclude} >> "$cfg"
      chown hass:hass "$cfg"
    fi

    ln -fns ${./helpers} /var/lib/hass/helpers-nic-os
    if [ -e "$cfg" ] && ! grep -q 'nic-os-managed: helpers$' "$cfg"; then
      if grep -Eq '^input_datetime:' "$cfg"; then
        echo "hass: existing 'input_datetime:' key in configuration.yaml; skipping managed helpers block" >&2
      else
        cat ${helpersInclude} >> "$cfg"
        chown hass:hass "$cfg"
      fi
    fi

    if [ -e "$cfg" ] && ! grep -q 'nic-os-managed: helpers-apartment' "$cfg"; then
      if grep -Eq '^(input_select|input_boolean|input_text):' "$cfg"; then
        echo "hass: existing input_select/input_boolean/input_text key in configuration.yaml; skipping managed helpers-apartment block" >&2
      else
        cat ${helpersApartmentInclude} >> "$cfg"
        chown hass:hass "$cfg"
      fi
    fi

    if [ -e "$cfg" ] && ! grep -q 'nic-os-managed: helpers-temperature' "$cfg"; then
      if grep -Eq '^input_number:' "$cfg"; then
        echo "hass: existing 'input_number:' key in configuration.yaml; skipping managed helpers-temperature block" >&2
      else
        cat ${helpersTemperatureInclude} >> "$cfg"
        chown hass:hass "$cfg"
      fi
    fi

    if [ -e "$cfg" ] && ! grep -q 'nic-os-managed: logger' "$cfg"; then
      if grep -Eq '^logger:' "$cfg"; then
        echo "hass: existing 'logger:' key in configuration.yaml; skipping managed logger block" >&2
      else
        cat ${loggerInclude} >> "$cfg"
        chown hass:hass "$cfg"
      fi
    fi

    # HA migrated the YAML `http:` block (loopback bind, X-Forwarded-For from
    # 127.0.0.1) into its UI storage and ignores it; it stops loading in 2027.2.
    # Drop the block, up to the next top-level key.
    # Only once HA's own store holds the migrated proxy settings: dropping the
    # YAML before that (e.g. a restored pre-migration backup) would leave HA
    # without use_x_forwarded_for, and every proxied request would get a 400.
    if [ -e "$cfg" ] && grep -q '^http:' "$cfg" \
      && ${pkgs.jq}/bin/jq -e '.data.yaml_migration_done == true and .data.stable.use_x_forwarded_for == true' \
        /var/lib/hass/.storage/http >/dev/null 2>&1; then
      ${pkgs.gawk}/bin/awk -f ${httpStrip} "$cfg" > "$cfg.tmp"
      chown hass:hass "$cfg.tmp"
      mv "$cfg.tmp" "$cfg"
    fi

    # Rewritten on every activation (unlike the append-once blocks above), so a
    # change to oidcInclude reaches the file before restartTriggers restarts HA.
    if [ -e "$cfg" ]; then
      if ! grep -q 'nic-os-managed: auth_oidc' "$cfg" && grep -Eq '^auth_oidc:' "$cfg"; then
        echo "hass: existing 'auth_oidc:' key in configuration.yaml; skipping managed block" >&2
      else
        ${pkgs.gawk}/bin/awk -f ${oidcStrip} "$cfg" > "$cfg.tmp"
        cat ${oidcInclude} >> "$cfg.tmp"
        if cmp -s "$cfg" "$cfg.tmp"; then
          rm -f "$cfg.tmp"
        else
          chown hass:hass "$cfg.tmp"
          mv "$cfg.tmp" "$cfg"
        fi
      fi
    fi
    )
  '';

  # ── Home Assistant RAM optimizations (RPi5 4 GB) ──────────────────────
  # Python/glibc creates one malloc arena per core by default; on a 4-core
  # RPi5 that wastes ~64 MB of virtual address space.  Cap at 2 arenas.
  systemd.services.home-assistant = {
    environment.MALLOC_ARENA_MAX = "2";
    # HA reads configuration.yaml, and the YAML automations and helpers it
    # includes, only at start; the activation script appends the managed blocks.
    restartTriggers = [
      oidcInclude
      helpersApartmentInclude
      helpersTemperatureInclude
      loggerInclude
      ./automations
      ./helpers
    ];
    # Intratone opens the door with a SIP MESSAGE inside the ring's call, and it
    # hangs that call up when its audio bridge can't spawn `ffmpeg` (libopus out,
    # libx264 for video): without it on PATH no ring ever opens the door.
    path = [ pkgs.ffmpeg-headless ];
    serviceConfig = {
      # ~430 MiB of anon at start: 512M was hit 257 times (2026-12-05..08), each
      # time pushing HA into swap while it loaded its integrations.
      MemoryMax = "768M";
      # psi-oom and earlyoom spare adj < 0. HA was SIGKILLed 28 times in 7 days
      # (2026-12-08): a cold start takes ~3.5 min, and rings, /door and the
      # REST-set door window are lost meanwhile.
      OOMScoreAdjust = -500;
      # Reclaim takes everyone else's pages first; HA sat at 90 MiB RAM and
      # 320 MiB swap, so every ring waited on swap-in.
      MemoryLow = "300M";
    };
  };

  # ── ha-linky: native systemd service ──────────────────────────────────
  users.users.ha-linky = {
    isSystemUser = true;
    group = "ha-linky";
  };
  users.groups.ha-linky = { };

  systemd.services.ha-linky = {
    description = "ha-linky Linky → Home Assistant bridge";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "home-assistant.service"
    ];
    wants = [ "network-online.target" ];
    # options.json is written by the activation script below; ha-linky reads it at start only.
    restartTriggers = [ (toString linkyKwhPrice) ];
    serviceConfig = {
      # After=home-assistant.service only waits for the unit to be marked
      # active, not for the Python app to bind :8123 (~30s on the Pi). Poll
      # until HA actually accepts connections so the first start doesn't race.
      ExecStartPre = pkgs.writeShellScript "wait-for-ha" ''
        for _ in $(${pkgs.coreutils}/bin/seq 1 60); do
          if ${pkgs.curl}/bin/curl -fsS --connect-timeout 2 -o /dev/null \
              http://127.0.0.1:8123/manifest.json 2>/dev/null; then
            exit 0
          fi
          ${pkgs.coreutils}/bin/sleep 2
        done
        echo "ha-linky: timed out waiting for Home Assistant on :8123" >&2
        exit 1
      '';
      ExecStart = "${haLinky}/bin/ha-linky";
      TimeoutStartSec = "180";
      Restart = "on-failure";
      RestartSec = "30";
      User = "ha-linky";
      Group = "ha-linky";
      # config.ts hardcodes /data/options.json; bind our real path read-only
      BindReadOnlyPaths = "/etc/home-assistant/ha-linky:/data";
      EnvironmentFile = "/etc/ha-linky/ha-linky.env";
    };
  };

  system.activationScripts.haLinkyBootstrap.text = ''
    (
        set -eu
        install -d -m 0755 /etc/ha-linky
        install -d -m 0755 /etc/home-assistant/ha-linky

        # Build ha-linky.env from the agenix-managed secret
        SUPERVISOR_TOKEN=$(cat /run/agenix/supervisor-token)
        cat > /etc/ha-linky/ha-linky.env <<EOF
    SUPERVISOR_TOKEN=$SUPERVISOR_TOKEN
    WS_URL=ws://127.0.0.1:8123/api/websocket
    EOF
        chown ha-linky:ha-linky /etc/ha-linky/ha-linky.env
        chmod 0640 /etc/ha-linky/ha-linky.env

        # Build options.json from agenix-managed secrets (use jq for safe JSON encoding)
        LINKY_TOKEN=$(cat /run/agenix/linky-token)
        LINKY_PRM=$(cat /run/agenix/linky-prm)
        ${pkgs.jq}/bin/jq -n \
          --arg token "$LINKY_TOKEN" \
          --arg prm "$LINKY_PRM" \
          '{meters:[{prm:$prm,token:$token,name:"Linky consumption",action:"sync",production:false}],costs:[{price:${toString linkyKwhPrice}}]}' \
          > /etc/home-assistant/ha-linky/options.json
        chown ha-linky:ha-linky /etc/home-assistant/ha-linky/options.json
        chmod 0640 /etc/home-assistant/ha-linky/options.json
    )
  '';

  nic.sso.clients.home-assistant = {
    name = "Home Assistant";
    callbackUrls = [ "${config.nic.services.home-assistant.public.publicUrl}/auth/oidc/callback" ];
    launchUrl = config.nic.services.home-assistant.public.publicUrl;
    public = true;
    pkce = true;
    secretGroup = "hass";
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.home-assistant = {
    backup = [ "unit" ];
    backupUnits = [ "hass-backup.service" ]; # backups.nix
    appUnits = [ "home-assistant.service" ];

    public = {
      order = 130;
      port = 8123;
      backend = "http://127.0.0.1:8123";
      tile = {
        name = "Home Assistant";
        icon = "home-assistant.svg";
        group = "Home & system";
        description = "Home automation";
        # Deep-link the tile straight to the "Mine" Lovelace dashboard (url_path
        # "mine-dashboard" above) instead of HA's root. Cosmetic only — HA is not
        # behind the path-mux, so this is not a muxPath.
        deepLink = "/mine-dashboard/";
        # Routed through the homepage-stats aggregator (:8087, daily-cached) like the
        # other tiles rather than the native `homeassistant` widget that polls HA
        # every 60s. Figures can be up to the aggregator's REFRESH_INTERVAL (24h)
        # stale — acceptable for a glanceable tile; the aggregator holds the HA
        # token, so no key is exposed here.
        #
        # Electricity, not entity counts. The previous three fields were
        # people_home / lights_on / switches_on, two of which could not move: one
        # `person.` entity makes "Home" a boolean, and there is not a single
        # `light.` entity on this install, so "Lights" was a permanent 0. What
        # replaced them each carry a comparison — see fetch_homeassistant.
        #
        # `format = "text"`, like Sure and Wealthfolio: the fetcher returns a
        # pre-formatted string with its delta already in brackets, because homepage
        # only renders an additionalField in `display: list` and drops it silently
        # in the default block renderer.
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/homeassistant";
          refreshInterval = 3600000;
          mappings = [
            # The last day Enedis actually reported (~2 days back), against the
            # mean of the seven before it.
            {
              field = "day";
              label = "Yesterday";
              format = "text";
            }
            {
              field = "cost";
              label = "30 days";
              format = "text";
            }
            # Voltalis heaters: consumed so far today, and how many rooms are on
            # right now — the one live figure on the tile.
            {
              field = "heating";
              label = "Heating";
              format = "text";
            }
          ];
        };
      };
    };
  };
}
