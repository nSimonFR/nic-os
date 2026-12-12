{
  config,
  lib,
  pkgs,
  apertureUrl,
  homepagePort,
  ...
}:
let
  # Secrets homepage-stats-env copies into /run/homepage-stats/env.
  homepageSecretFiles = map (n: config.age.secrets.${n}.file) [
    "immich-api-key"
    "agent-brokered-env"
    "nextcloud-homepage-password"
    "wealthfolio-sync-env"
  ];

  # Every service that declared a public face, in `public.order`
  # (hosts/rpi5/lib/service-registration.nix). Was services-registry.nix.
  #
  # A service with no `tile` is routed but renders nothing — the front proxy, the
  # MCP gateway, the notify aggregator, the Epic captcha portal, and homepage
  # itself.
  visibleEntries = builtins.filter (e: e.tile != null) config.nic.publicEntries;

  # Section order on the page; the values are the `tile.group` enum
  # (lib/service-registration.nix). Tile order within a section is `public.order`.
  groupOrder = [
    "Finance"
    "Docs & media"
    "Life"
    "Home & system"
    "Dev & AI"
  ];

  # Two sources of tiles, flattened to one shape before anything sorts or groups
  # them, so the rest of this file never asks which kind it is holding.
  #
  # publicUrl already folds in the port rule (omitted on 443, the bare-URL funnel)
  # and the path-mux prefix. deepLink is the cosmetic tail — only Home Assistant
  # sets one, to land on its "Mine" dashboard.
  serviceTiles = map (
    e:
    e.tile
    // {
      inherit (e) order;
      href =
        if e.tile.link then
          e.publicUrl + lib.optionalString (e.tile.deepLink != null) e.tile.deepLink
        else
          null;
    }
  ) visibleEntries;

  # Things this host neither runs nor routes — Aperture only, see
  # `nic.externalTiles` in lib/service-registration.nix. href is given outright.
  externalTiles = map (e: e.tile // { inherit (e) order href; }) config.nic.externalTiles;

  # One number line for both lists. Ties break on name so the order is stable
  # across evals even though the uniqueness assertion covers services only.
  allTiles = lib.sort (a: b: if a.order != b.order then a.order < b.order else a.name < b.name) (
    serviceTiles ++ externalTiles
  );

  statsPrefix = "http://127.0.0.1:8087/";

  # Icon names as homepage resolved them; mdi-/si- icons are monochrome and
  # are drawn as a CSS mask so they follow the text colour.
  iconOf =
    icon:
    if lib.hasPrefix "http" icon then
      {
        src = icon;
        mask = false;
      }
    else if lib.hasPrefix "mdi-" icon then
      {
        src = "https://cdn.jsdelivr.net/npm/@mdi/svg@7.4.47/svg/${lib.removePrefix "mdi-" icon}.svg";
        mask = true;
      }
    else if lib.hasPrefix "si-" icon then
      {
        src = "https://cdn.jsdelivr.net/npm/simple-icons@13.21.0/icons/${lib.removePrefix "si-" icon}.svg";
        mask = true;
      }
    else
      {
        src = "https://cdn.jsdelivr.net/gh/homarr-labs/dashboard-icons/${
          if lib.hasSuffix ".png" icon then "png" else "svg"
        }/${icon}";
        mask = false;
      };

  # No tile pings its service: liveness is Beszel's job, and a browser poll
  # would keep every socket-activated backend awake.
  mkTile =
    t:
    let
      i = iconOf t.icon;
    in
    {
      inherit (t) name;
      description = t.description or null;
      href = t.href or null;
      icon = i.src;
      inherit (i) mask;
      widget =
        if (t.widget or null) == null then
          null
        else
          {
            key = lib.removePrefix statsPrefix t.widget.url;
            inherit (t.widget) mappings;
          };
    };

  widgets = builtins.filter (w: w != null) (map (t: t.widget) allTiles);
  # Fetched by name on every request (stats.py LIVE_KEYS); the rest come from
  # the daily cache in one request.
  liveKeys = [
    "memos"
    "blocky"
    "agentvault"
  ];
  refreshOf =
    keys:
    lib.foldl' lib.min 3600000 (
      map (w: w.refreshInterval or 3600000) (
        builtins.filter (w: builtins.elem (lib.removePrefix statsPrefix w.url) keys) widgets
      )
    );
  widgetKeys = map (w: lib.removePrefix statsPrefix w.url) widgets;

  quickLinks = [
    {
      name = "GitHub Notifications";
      icon = "github.svg";
      href = "https://github.com/notifications";
    }
    {
      name = "Tailscale Admin";
      icon = "tailscale.svg";
      href = "https://login.tailscale.com/admin/machines";
    }
    {
      name = "nic-os PRs";
      icon = "github.svg";
      href = "https://github.com/nSimonFR/nic-os/pulls";
    }
    {
      name = "IT Tools";
      icon = "si-hackthebox";
      href = "https://it-tools.tech/";
    }
    {
      name = "BentoPDF";
      icon = "mdi-file-pdf-box";
      href = "https://bentopdf.com/";
    }
  ];

  # The page renders each theme as a section of service rows (logo, name,
  # description, three stat columns; stat-less services last) in two columns,
  # and the quick links as the header nav; see index.html. `columns` is unused.
  groups = builtins.filter (g: g.tiles != [ ]) (
    [
      {
        name = "Quick Links";
        columns = 5;
        header = false;
        tiles = map mkTile quickLinks;
      }
    ]
    ++ map (group: {
      name = group;
      columns = 5;
      header = true;
      tiles = map mkTile (builtins.filter (t: t.group == group) allTiles);
    }) groupOrder
  );

  pageConfig = {
    inherit groups liveKeys;
    refresh = refreshOf (lib.subtractLists liveKeys widgetKeys);
    liveRefresh = refreshOf liveKeys;
    # The header band reads stats.py's agenda/yesterday keys, the bottom lines
    # its week/listening keys, at the liveRefresh pace; yesterday's entry links
    # into Memos.
    memosUrl = config.nic.services.memos.public.publicUrl;
    # An agenda line opens Calino, where both calendars are.
    calinoUrl = config.nic.services.calino.public.publicUrl;
    weather = {
      label = "Paris";
      latitude = 48.8566;
      longitude = 2.3522;
      refresh = 900000;
      # The forecast panel's "Prévisions complètes" link.
      url = "https://meteofrance.com/previsions-meteo-france/paris/75000";
    };
  };

  # A static page in place of gethomepage (Next.js, ~110 MiB RAM+swap,
  # 2026-12-02). The browser reads homepage-stats through /stats/.
  page = pkgs.writeTextDir "index.html" (
    builtins.replaceStrings
      [ "@CONFIG@" "@FAVICON@" "@SEARCH_URL@" ]
      [
        (builtins.replaceStrings [ "</" ] [ "<\\/" ] (builtins.toJSON pageConfig))
        (iconOf "nixos.svg").src
        # The tailnet origin: the browser makes this request. First search of
        # the day pays SearXNG's ~9 s cold start.
        "${config.nic.services.searxng.public.publicUrl}/search"
      ]
      (builtins.readFile ./homepage/index.html)
  );

in
{
  assertions = map (w: {
    assertion = w.type == "customapi" && lib.hasPrefix statsPrefix w.url;
    message = "homepage tile widget ${w.url}: every widget must read homepage-stats (${statsPrefix}<key>)";
  }) widgets;

  # Bound to localhost; Tailscale Serve proxies the tailnet port to it.
  services.nginx.virtualHosts.homepage = {
    listen = [
      {
        addr = "127.0.0.1";
        port = homepagePort;
        ssl = false;
      }
    ];
    root = page;
    locations."/".extraConfig = "add_header Cache-Control no-cache;";
    locations."/stats/".proxyPass = statsPrefix;
  };

  # Oneshot: the API keys homepage-stats reads, generated from agenix secrets.
  systemd.services.homepage-stats-env = {
    description = "Generate the homepage-stats environment file with secrets";
    # The script names only paths, so a rotated secret would not regenerate it.
    restartTriggers = homepageSecretFiles;
    wantedBy = [ "multi-user.target" ];
    before = [ "homepage-stats.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      # Read only by root (homepage-stats).
      umask 077
      mkdir -p /run/homepage-stats
      chmod 700 /run/homepage-stats
      rm -f /run/homepage-stats/env
      cat > /run/homepage-stats/env <<ENVEOF
      HOMEPAGE_VAR_IMMICH_KEY=$(cat ${config.age.secrets.immich-api-key.path})
      HOMEPAGE_VAR_SURE_KEY=$(grep SURE_API_KEY ${config.age.secrets.agent-brokered-env.path} | cut -d= -f2)
      HOMEPAGE_VAR_HA_TOKEN=$(grep HA_TOKEN ${config.age.secrets.agent-brokered-env.path} | cut -d= -f2)
      HOMEPAGE_VAR_NEXTCLOUD_PASSWORD=$(tr -d '\r\n' < ${config.age.secrets.nextcloud-homepage-password.path})
      # Wealthfolio has no API key, only a session cookie behind a password —
      # the same one the Sure mirror logs in with, so it is read from that
      # secret rather than stored a second time. The single quotes are stripped
      # here because this file is parsed by the fetcher, not by systemd.
      HOMEPAGE_VAR_WEALTHFOLIO_PASSWORD=$(grep WF_PASSWORD ${config.age.secrets.wealthfolio-sync-env.path} | cut -d= -f2- | tr -d "'\"")
      ENVEOF
    '';
  };

  # Tiny stats aggregation API for homepage widgets that need data from multiple endpoints
  systemd.services.homepage-stats = {
    description = "Homepage stats aggregation (JSON on :8087)";
    wantedBy = [ "multi-user.target" ];
    # Ordered after wealthfolio because a rebuild restarts both, and its fetcher
    # logs in over HTTP — losing that race writes a connection-refused error
    # into the daily cache. Ordering is not a guarantee (systemd starts, it does
    # not wait for the port), which is why an errored key is now retried rather
    # than frozen; this just makes the race rare instead of routine.
    after = [
      "homepage-stats-env.service"
      "wealthfolio.service"
    ];
    wants = [ "homepage-stats-env.service" ];
    # A rotated secret rewrites the env file; the fetcher reads it at start.
    restartTriggers = homepageSecretFiles;
    serviceConfig = {
      Type = "simple";
      Restart = "on-failure";
      RestartSec = "10s";
      # systemd auto-creates /var/lib/homepage-stats and exports
      # STATE_DIRECTORY for the cache file.
      StateDirectory = "homepage-stats";
      ExecStart = "${pkgs.nicos-scripts}/bin/homepage-stats";
      Environment = [
        "HOMEPAGE_ENV_FILE=/run/homepage-stats/env"
        "CURL_BIN=${pkgs.curl}/bin/curl"
        "SQLITE_BIN=${pkgs.sqlite}/bin/sqlite3"
        "PSQL_BIN=${pkgs.postgresql}/bin/psql"
        "RUNUSER_BIN=${pkgs.util-linux}/bin/runuser"
        "SYSTEMCTL_BIN=${pkgs.systemd}/bin/systemctl"
        # The Aperture tile's source. Passed in rather than defaulted in Python so
        # the flake's `apertureUrl` stays the single place the tailnet name is
        # spelled — fetch_aperture's default is only there for the tests.
        "APERTURE_METRICS_URL=${apertureUrl}/metrics"
        # Backend health tiles. Read from the owning modules so a new bridge or a
        # moved port follows by itself.
        "BRIDGE_DBS=${lib.concatStringsSep "," config.nic.services.matrix-bridges.postgresDatabases}"
        "BLOCKY_METRICS_URL=http://127.0.0.1:${toString config.services.blocky.settings.ports.http}/metrics"
        "HERMES_HOME=${config.users.users.nsimon.home}/.hermes"
        # The work calendar is a webcal feed Nextcloud cannot serve over CalDAV;
        # the agenda reads ics-mirror's windowed copy (knowledge/calino.nix).
        "AGENDA_FEEDS=/var/lib/ics-mirror/public/trusk.ics"
      ];
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.homepage = {
    backup = [ "none" ];
    backupNote = "the page is generated from nic.services.*.public; the stats aggregator only caches";
    appUnits = [ "homepage-stats.service" ];

    # No tile: the dashboard does not link to itself.
    public = {
      order = 360;
      port = homepagePort;
      backend = "http://127.0.0.1:${toString homepagePort}";
    };
  };
}
