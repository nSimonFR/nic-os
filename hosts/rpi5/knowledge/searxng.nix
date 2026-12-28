# SearXNG, metasearch with no index of its own: engines see the Pi, never a browser cookie.
# Flask's built-in server, not uWSGI, whose instance would be a host-wide singleton. It does
# not log queries: searx pins werkzeug to WARNING unless `general.debug` is set.
{ config, tailnetFqdn, ... }:
let
  internalPort = 13349; # Flask bind, loopback only
  proxyPort = 8380; # socket-activate proxy; Tailscale Serve → here
in
{
  services.searx = {
    enable = true;
    domain = tailnetFqdn; # only read under configureNginx, which is off

    # SEARXNG_SECRET, envsubst'd into /run/searx/settings.yml by searx-init.
    # Upstream's default is the store-readable literal "ultrasecretkey".
    environmentFile = "/run/agenix/searxng-env";

    settings = {
      # Merge over upstream's settings.yml. The attrset form means the same as
      # `true`, plus it drops three engines outright — `disabled` would not:
      # SearXNG still runs a disabled engine's init() at import, and all three
      # fail there (wikidata's SPARQL endpoint 403s; ahmia and torch want a Tor
      # proxy this box does not have). Plain `wikipedia` is unaffected.
      use_default_settings.engines.remove = [
        "wikidata"
        "ahmia"
        "torch"
      ];

      general = {
        instance_name = "nic-os search";
        debug = false; # load-bearing: this is what keeps queries out of the journal
        enable_metrics = false; # in-memory only, wiped by every restart
      };

      # Preferences live here, not in a cookie: SearXNG has no accounts, so the
      # preferences page's 21 cookies are per-browser and per-device, share a
      # port-blind jar with every other app on this host, and carry no SameSite
      # (a POST search from the URL bar can drop them). Server-side they hold
      # everywhere, and a cookie is only needed to deviate.
      server = {
        port = internalPort;
        bind_address = "127.0.0.1";
        # opensearch.xml and other absolute links are built from this, so it has
        # to be the Serve origin rather than the loopback bind.
        base_url = "${config.nic.services.searxng.public.publicUrl}/";
        secret_key = "$SEARXNG_SECRET";
        image_proxy = true; # thumbnails via this box, not the origin host
      };

      search = {
        # json on top of the default html: the agents on this box get a search
        # API at /search?q=…&format=json, which wakes the service like any
        # other request.
        formats = [
          "html"
          "json"
        ];
        # One upstream request per keystroke — only affordable because the
        # service no longer sleeps; it used to race a cold start.
        autocomplete = "google";
      };

      # Upstream 3.0. Caps how long one slow engine can hold the page; one that
      # misses it is dropped from that query only. Kept engines answer ≤0.5 s.
      outgoing.request_timeout = 1.5;

      ui = {
        center_alignment = true;
        results_on_new_tab = true;
        theme_args.simple_style = "black";
      };

      # All eleven upstream entries, restated deliberately: `plugins` is the one
      # key update_settings assigns wholesale instead of merging
      # (settings_loader.py:142-144), so listing only the two flipped here would
      # deactivate the other nine. Quoted names are entry points, not a path.
      plugins = {
        "searx.plugins.calculator.SXNGPlugin".active = true;
        "searx.plugins.infinite_scroll.SXNGPlugin".active = true; # upstream: false
        "searx.plugins.hash_plugin.SXNGPlugin".active = true;
        "searx.plugins.self_info.SXNGPlugin".active = true;
        "searx.plugins.unit_converter.SXNGPlugin".active = true;
        "searx.plugins.ahmia_filter.SXNGPlugin".active = true;
        "searx.plugins.hostnames.SXNGPlugin".active = true;
        "searx.plugins.time_zone.SXNGPlugin".active = true;
        "searx.plugins.oa_doi_rewrite.SXNGPlugin".active = true; # upstream: false
        "searx.plugins.tor_check.SXNGPlugin".active = false;
        "searx.plugins.tracker_url_remover.SXNGPlugin".active = true;
      };

      # Upstream's default engines (google, duckduckgo, startpage, brave) all refuse this IP. These
      # answered when queried alone (2026-09-01). Rejected: mojeek, presearch, qwant (CAPTCHA or
      # denied); yahoo, stract, right dao, yep, ask (HTTP errors); yacy, mwmbl (timeouts); crowdview
      # (forums only); encyclosearch (dilutes). To retest one, flip `disabled` here or tick it in
      # Preferences → Engines.
      engines = [
        # The only Google engine that works: plain `google` is retired (`inactive`) and returns zero
        # results even when forced. No key needed.
        # weight 3 multiplies the score, so it favours Google without overriding a consensus of
        # several engines.
        {
          name = "google cse";
          disabled = false;
          weight = 3;
        }
        {
          name = "duckduckgo";
          disabled = true;
        }
        {
          name = "startpage";
          disabled = true;
        }
        {
          name = "brave";
          disabled = true;
        }

        {
          name = "bing";
          disabled = false;
        } # carries the result set
        {
          name = "fynd";
          disabled = false;
        }
        # Disabled for speed: 0.9-1.5 s alone vs ≤0.5 s for the rest, and a page
        # waits for its slowest engine — 1.3-2.0 s with it, ~0.6 s without
        # (measured 2026-11-08).
        {
          name = "seznam";
          disabled = true;
        }
        # The only other real general index here. Queries reach it from this box
        # rather than the browser, which is the point of a metasearch proxy.
        {
          name = "yandex";
          disabled = false;
        }
        {
          name = "wiby";
          disabled = false;
        } # small-web long tail
        # searchmysite left at upstream's disabled: Cloudflare 403s /search/?q=
        # from this IP whatever the user-agent (2026-11-08).
      ];
    };
  };

  # Lazy start, no idle sleep: as the browser's default search engine, the ~10 s cold start was
  # too much. Costs ~175-185 MB warm.
  services.socketActivate.searxng = {
    enable = true;
    realUnit = "searx.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString internalPort}";
    idleSec = null;
    readyProbe = {
      # Returns a literal "OK" with no template, engine or cookie involved.
      url = "http://127.0.0.1:${toString internalPort}/healthz";
      expectStatus = 200;
      timeoutSec = 90; # ~10 s measured cold; the rest is page-cache margin
    };
  };

  systemd.services.searx.serviceConfig = {
    # SearXNG's expiring SQLite cache (engine tokens, tracker patterns) lives at
    # $TMPDIR/sxng_cache_*.db. Under PrivateTmp it dies with the unit, so point
    # TMPDIR at a cache dir that outlives a restart (and would have outlived an
    # idle-stop, back when there was one).
    CacheDirectory = "searx";
    CacheDirectoryMode = "0700";
    Environment = [ "TMPDIR=/var/cache/searx" ];

    # It fetches attacker-influenced URLs and parses the HTML that comes back,
    # so box it in: network and its own cache dir, nothing else.
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    NoNewPrivileges = true;
    PrivateDevices = true;
    ProtectKernelTunables = true;
    ProtectControlGroups = true;
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
      # Needed despite the process only speaking TCP: glibc's NSS uses a Unix
      # socket, and every query here starts with a DNS lookup.
      "AF_UNIX"
    ];

    # No MemoryHigh/MemoryMax: until platform/memory.nix the memory cgroup was
    # off and none was ever measured for this unit. earlyoom and psi-oom are
    # the backstop.
  };

  nic.services.searxng = {
    backup = [ "none" ];
    backupNote =
      "stateless — settings come from the Nix store, /var/cache/searx holds only "
      + "re-fetchable engine data, and preferences live in the visitor's cookie";

    appUnits = [ "searx.service" ];

    public = {
      order = 195;
      port = 3970;
      backend = "http://127.0.0.1:${toString proxyPort}";
      # NEVER: a public metasearch instance is an open proxy that gets this
      # box's IP CAPTCHA'd.
      funnel = false;
      # Routed but renders nothing: homepage's search bar points straight here,
      # so a tile would just be a card you click to reach a box you type into.
      # `order` still sequences the serve command, and is asserted unique.
      tile = null;
    };
  };
}
