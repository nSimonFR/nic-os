# Calino, a web calendar over Nextcloud's CalDAV/CardDAV (pkgs/services/calino.nix). A static
# SPA with no process or store of its own; credentials sit in the browser. One nginx vhost on
# 127.0.0.1:<internalPort>:
#
#   /                            → static files from the store
#   /nextcloud/remote.php/dav/   → 127.0.0.1:8091 (Nextcloud's DAV endpoint)
#   /feeds/                      → windowed .ics files written by ics-mirror
#
# Its own `tailscale serve` port, not the 443 path-mux: the router has no `basename` and Vite's
# base is '/', so it only works at an origin root.
#
# DAV is proxied on the same origin because SabreDAV has no CORS support.
#
# ics-mirror exists because Calino stores every webcal event in localStorage (~5 MB per
# origin): the TRUSK feed (6234 events, 9.8 MB) overflowed it and saving silently stopped. The
# mirror keeps a -3/+12-month window (~370 kB).
#
# ⚠ Never put the TRUSK feed in Nextcloud: this origin is tailnet-only, Nextcloud is on the
#   public funnel.
{
  config,
  pkgs,
  tileStat,
  ...
}:
let
  internalPort = 13347;

  # Written by ics-mirror.service, read by the `/feeds/` location below. Not a
  # nix-store path: the contents change on a timer, not on a rebuild.
  mirrorDir = "/var/lib/ics-mirror";
  mirrorOutDir = "${mirrorDir}/public";

  # Same fixpoint as showmycards.nix:49 — read back the publicUrl derived from
  # the port declared in nic.services.calino.public below, instead of spelling
  # the origin twice.
  siteUrl = config.nic.services.calino.public.publicUrl;

  # Single-consumer package, so it stays a callPackage at its one use site
  # rather than an overlay entry (see pkgs/overlay.nix's header).
  calino = pkgs.callPackage ../../../pkgs/services/calino.nix { inherit siteUrl; };

  # Nextcloud's internal nginx vhost (nextcloud.nix:18).
  nextcloudBackend = "http://127.0.0.1:8091";
in
{
  services.nginx.virtualHosts."calino" = {
    listen = [
      {
        addr = "127.0.0.1";
        port = internalPort;
        ssl = false;
      }
    ];
    root = "${calino}/share/calino/dist";

    # This nginx has recommendedGzipSettings / ProxySettings / Optimisation all
    # FALSE (verified), so gzip is opt-in per vhost and every proxy header is
    # hand-written below.
    extraConfig = ''
      absolute_redirect off;

      gzip on;
      gzip_vary on;
      gzip_min_length 1024;
      gzip_proxied any;
      gzip_comp_level 5;
      gzip_types text/plain text/css text/javascript application/javascript
                 application/json application/manifest+json image/svg+xml;
    '';

    locations = {
      # SPA fallback: every route in App.tsx is client-side, so a deep link must
      # return index.html rather than 404.
      "/" = {
        tryFiles = "$uri $uri/ /index.html";
      };

      # Vite content-hashes everything under /assets/, so these are safe to pin
      # forever.
      "/assets/" = {
        extraConfig = ''
          add_header Cache-Control "public, max-age=31536000, immutable" always;
        '';
      };

      # These two must NEVER be cached, or a version bump can never land: the
      # HTML is what names the new hashed assets, and the SW is what replaces
      # the old ones. (`add_header` does not merge across levels, so each
      # location restates what it needs.)
      "= /index.html" = {
        extraConfig = ''
          add_header Cache-Control "no-store" always;
        '';
      };
      "= /sw.js" = {
        # docs/DOCKER.md: "Ensure your reverse proxy returns
        # Service-Worker-Allowed: / header for /sw.js". Without it the worker is
        # scope-limited to its own directory and offline mode silently does
        # nothing.
        extraConfig = ''
          add_header Service-Worker-Allowed "/" always;
          add_header Cache-Control "no-store" always;
        '';
      };

      # DAV auto-discovery lands at an origin's root; point it at the mount
      # below. Mirrors front-proxy.nix:178-179.
      "= /.well-known/caldav" = {
        return = "301 /nextcloud/remote.php/dav/";
      };
      "= /.well-known/carddav" = {
        return = "301 /nextcloud/remote.php/dav/";
      };

      # Blast-radius guard. A Nextcloud app password is full-account, so the
      # credential Calino holds in localStorage would otherwise reach every
      # file in Files too. Refuse the files endpoint — a longer prefix than the
      # DAV mount below, so nginx picks it first.
      "^~ /nextcloud/remote.php/dav/files/" = {
        return = "403";
      };

      # ── Same-origin DAV ────────────────────────────────────────────────────
      # The mount path MUST be /nextcloud/remote.php/dav/. Nextcloud builds DAV
      # hrefs as OC::$WEBROOT . '/remote.php/dav/', and overwritewebroot
      # (=/nextcloud) applies because overwritecondaddr="^127\.0\.0\.1$" matches
      # unconditionally here — nginx reaches php-fpm over a unix socket, so
      # REMOTE_ADDR is always 127.0.0.1. Every href in a multistatus therefore
      # carries /nextcloud, and a shorter alias would break multiget and
      # sync-collection on the second hop.
      "^~ /nextcloud/remote.php/dav/" = {
        proxyPass = "${nextcloudBackend}/remote.php/dav/";
        extraConfig = ''
          # $host is the Host header WITHOUT the port, so this yields the bare
          # tailnet FQDN and satisfies Nextcloud's trusted_domains even though
          # the browser dialled :3800. Same shape as front-proxy.nix:50.
          proxy_set_header Host $host;
          proxy_set_header X-Real-IP $remote_addr;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto https;

          # ⚠ LOAD-BEARING, NOT POLISH. Cookies are host-scoped and
          # PORT-AGNOSTIC, so :3800 and :443 share one jar, and Nextcloud scopes
          # its cookies to path=/nextcloud — an exact prefix of this mount.
          # Without these two lines the calendar is broken for exactly the
          # person who is also logged into Nextcloud:
          #   * apps/dav Auth.php::requiresCSRFCheck — PROPFIND/REPORT/PUT/
          #     DELETE are not in $methodsWithoutCsrf, so a live session cookie
          #     makes isLoggedIn() true with DAV_AUTHENTICATED null → 401 "CSRF
          #     check not passed." BEFORE Basic auth is ever read. (Symptom:
          #     works in a private window, 401s in the normal one.)
          #   * Auth.php::auth's "//Fix for broken webdav clients" branch — GET
          #     skips the CSRF gate and returns the SESSION user's principal,
          #     silently ignoring the Authorization header.
          #   * Each DAV response's Set-Cookie would clobber the :443 session,
          #     logging you out of Nextcloud from the calendar tab.
          proxy_set_header  Cookie "";
          proxy_hide_header Set-Cookie;

          client_max_body_size 32m;      # ICS imports
          proxy_request_buffering off;
          proxy_buffering off;
          proxy_read_timeout 300s;
          proxy_send_timeout 300s;
        '';
      };

      # Tombstone for the retired passthrough. Without it `/gcal/…` falls through
      # to the SPA fallback and answers 200 with index.html — so a browser still
      # holding the old subscription would hand HTML to an ICS parser and see an
      # empty calendar rather than an error. 410 says what actually happened.
      # Delete this once no browser has a /gcal/ subscription left.
      "^~ /gcal/" = {
        return = "410";
      };

      # Written by ics-mirror.service below; subscribe to <origin>/feeds/<slug>.ics. The feed's
      # secret token stays in the agenix secret, never in the browser.
      # ⚠ Leave Calino's "Proxy URL" field empty: it would need an open relay.
      "^~ /feeds/" = {
        # Trailing slash on both sides: `alias` replaces the matched prefix, so
        # /feeds/trusk.ics resolves to <mirrorOutDir>/trusk.ics.
        alias = "${mirrorOutDir}/";
        extraConfig = ''
          limit_except GET HEAD {
            deny all;
          }

          # The mirror rewrites these on a timer and Calino re-fetches on its own
          # refresh interval, so a cached copy would just pin a stale calendar.
          add_header Cache-Control "no-store" always;

          # No directory listing: the slugs are not secret, but there is no
          # reason to enumerate them either.
          autoindex off;

          # ~370 kB of highly repetitive text — the one place on this vhost where
          # gzip earns its keep. (`gzip_types` in extraConfig above does not list
          # text/calendar, so name it here.)
          gzip_types text/calendar;
        '';
      };
    };
  };

  # ── ICS mirror ──────────────────────────────────────────────────────────────
  # Fetches each feed in the agenix secret, windows it, writes <slug>.ics into
  # mirrorOutDir for the `/feeds/` location above. See WHY THE ICS MIRROR in the
  # header for what this replaces and why it is not a CalDAV write.
  systemd.services.ics-mirror = {
    description = "Mirror remote ICS feeds, windowed, for Calino to subscribe to";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = {
      ICS_MIRROR_FEEDS_FILE = config.age.secrets.calino-ics-feeds.path;
      ICS_MIRROR_OUT_DIR = mirrorOutDir;
      ICS_MIRROR_STATE_DIR = mirrorDir;
      # -3/+12 months. Measured on the TRUSK feed: 6234 events → 216, 9.8 MB →
      # 370 kB. Widening this is the knob to turn if you need more back-scroll;
      # the ~5 MB localStorage cap is the ceiling it is trading against.
      ICS_MIRROR_BACK_DAYS = "92";
      ICS_MIRROR_FWD_DAYS = "365";
    };
    serviceConfig = {
      Type = "oneshot";
      # root only to read the 0400 feeds secret; it writes nowhere else. The
      # StateDirectory is 0755 so the nginx worker can read what it writes.
      User = "root";
      StateDirectory = "ics-mirror";
      StateDirectoryMode = "0755";
      ExecStart = "${pkgs.nicos-scripts}/bin/ics-mirror";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
      # AF_UNIX is load-bearing, not boilerplate: glibc's NSS talks to
      # systemd-resolved over /run/systemd/resolve/io.systemd.Resolve, so without
      # it every fetch dies on name resolution rather than on the network.
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
    };
  };
  systemd.timers.ics-mirror = {
    description = "Refresh the windowed ICS mirrors";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      # ⚠ This is NOT what bounds freshness. Google serves the private
      # `basic.ics` from its own publishing cache and has historically lagged
      # real edits by hours, so polling faster buys nothing. 15 min keeps the
      # worst-case OUR side adds small; `last_changed_at` in
      # /var/lib/ics-mirror/state.json records when the body actually moved, so
      # the real cadence can be measured and this re-tuned on evidence.
      OnUnitActiveSec = "15min";
      Persistent = true;
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────
  nic.services.calino = {
    backup = [ "none" ];
    backupNote = ''
      stateless — static files out of the nix store. The only state (the CalDAV
      URL + app password, plus a Dexie event cache) lives in the browser. The
      calendars themselves are Nextcloud's, already covered by its Postgres dump
      and /mnt/data. /var/lib/ics-mirror is a regenerable cache: every file in it
      is rebuilt from the upstream feeds on the next timer tick.
    '';
    appUnits = [
      "ics-mirror.timer"
      "ics-mirror.service"
    ];

    public = {
      # Directly after Nextcloud (30), which is the store these numbers come from;
      # AFFiNE moved up to 25 to make that pair adjacent.
      order = 90;
      port = 3800;
      backend = "http://127.0.0.1:${toString internalPort}";
      tile = {
        name = "Calino";
        icon = "mdi-calendar-month";
        group = "Life";
        description = "Calendar (Nextcloud CalDAV)";
        # Calino has no store, no database and no process, so unlike every other
        # tile there is nothing of its own to read — these come from the calendars
        # it renders, i.e. Nextcloud's CalDAV. See fetch_calino for why all three
        # are counts obtained with a server-side filter rather than computed from
        # oc_calendarobjects (recurrence).
        stats = {
          key = "calino";
          fields = [
            (tileStat "today" "Today" "number")
            (tileStat "week" "7 days" "number")
            (tileStat "tasks" "Tasks due" "number")
          ];
        };
      };
    };
  };
}
