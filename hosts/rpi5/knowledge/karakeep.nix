# hosts/rpi5/knowledge/karakeep.nix
#
# Karakeep (ex-Hoarder) — AI-tagged bookmark / read-later app. Native nixpkgs
# 25.11 `services.karakeep` module: builds for aarch64, stores everything in
# SQLite under /var/lib/karakeep (no Postgres setup), and auto-manages its own
# Meilisearch instance for full-text search.
#
# AI auto-tagging/summaries run through tiny-llm-gate → beast Ollama (local,
# zero external cost). No agenix secret: karakeep-init generates MEILI_MASTER_KEY
# + NEXTAUTH_SECRET into /var/lib/karakeep/settings.env on first boot.
#
# Memory-constrained RPi5: the stack (web + workers + Meilisearch) sleeps after
# 10 min idle via the socket-activation pattern (hosts/rpi5/lib/socket-activate.nix,
# same as paperless), returning to ~0 RAM at rest.
#
# Local headless Chromium (screenshots + full-page archival) is DISABLED: nixpkgs
# has no cached aarch64 build at our pinned rev, so browser.enable = true would
# compile Chromium from source on the Pi (multi-hour, OOM-thrash risk). Karakeep
# keeps link crawling, readable-text extraction, favicons, AI tagging/summaries,
# embeddings and full-text search without it. To restore screenshots later,
# offload the browser to beast (x86_64, cached) and set BROWSER_WEB_URL.
{
  config,
  pkgs,
  lib,
  tailnetFqdn,
  tinyLlmGateUrl,
  ...
}:
let
  webPort = 13200; # karakeep-web PORT (real backend bind)
  proxyPort = 8210; # socket-activate proxy listen; Tailscale Serve points here
  # External tailnet HTTPS port: declared once in nic.services.karakeep.public
  # below, which also derives publicUrl for NEXTAUTH_URL.
in
{
  services.karakeep = {
    enable = true;
    browser.enable = false; # local Chromium disabled — no cached aarch64 build (see header)
    meilisearch.enable = true; # auto-enables services.meilisearch (:7700, dev/keyless on localhost)

    extraEnvironment = {
      PORT = toString webPort;

      # Bind localhost only (Next.js honours HOSTNAME). The only tailnet ingress
      # is the socket-activate proxy → Tailscale Serve; :13200 must never be
      # reachable directly on the tailnet interface.
      HOSTNAME = "127.0.0.1";

      # Public URL behind the Tailscale Serve proxy — used for NextAuth callbacks.
      NEXTAUTH_URL = config.nic.services.karakeep.public.publicUrl;

      DISABLE_NEW_RELEASE_CHECK = "true";

      # Admin account is set up, so lock down public registration: no new
      # signups and the signup button is hidden in the UI. Existing users
      # (us) can still sign in. NOT DISABLE_PASSWORD_AUTH — that would disable
      # the local login form entirely, and no OAuth provider is configured.
      DISABLE_SIGNUPS = "true";

      # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix); the secret
      # comes from nic.sso.clients.karakeep.envFile. Linking by email is safe:
      # Pocket ID emails are admin-set and DISABLE_SIGNUPS blocks new accounts.
      OAUTH_WELLKNOWN_URL = "${config.nic.sso.issuer}/.well-known/openid-configuration";
      OAUTH_CLIENT_ID = "karakeep";
      OAUTH_PROVIDER_NAME = "Pocket ID";
      OAUTH_ALLOW_DANGEROUS_EMAIL_ACCOUNT_LINKING = "true";
      # SSO only: the server rejects passwords and /signin goes straight to
      # Pocket ID. API keys keep working (Hermes MCP); unset to recover.
      DISABLE_PASSWORD_AUTH = "true";
      OAUTH_AUTO_REDIRECT = "true";

      # ── AI auto-tagging via local inference (tiny-llm-gate → beast Ollama) ──
      OPENAI_API_KEY = "ollama"; # value ignored by tiny-llm-gate
      OPENAI_BASE_URL = "${tinyLlmGateUrl}/v1"; # http://127.0.0.1:4001/v1
      INFERENCE_TEXT_MODEL = "gemma4:e4b"; # text tagging/summaries on beast
      INFERENCE_IMAGE_MODEL = "gemma4:e4b"; # image tagging (drop if not multimodal)
      EMBEDDING_TEXT_MODEL = "text-embedding-3-small"; # → qwen3-embedding:8b via gate alias

      # The crawler parses each page in a child process (default cap 512 MiB).
      # Pages that fail grew it to 410-588 MiB and were retried at every wake,
      # twice in the minutes before a watchdog reset (2026-12-08).
      CRAWLER_PARSER_MEM_LIMIT_MB = "256";
      CRAWLER_PARSE_TIMEOUT_SEC = "30";
    };
  };

  # No PrivateUsers override needed: the only karakeep unit that sets
  # PrivateUsers=true is karakeep-browser, which we don't enable. The remaining
  # units (karakeep-init/-workers/-web) run as the static `karakeep` user with
  # PrivateTmp only, which works fine on the RPi5 (no user namespaces).

  # Order the search backend ahead of the consumers so a cold wake doesn't hit
  # Meilisearch before it is listening. meilisearch is a sleepWith worker below
  # (wantedBy = karakeep-web), so this only adds ordering — no dependency cycle.
  systemd.services.karakeep-web.after = [
    "meilisearch.service"
    "pocket-id-clients.service"
  ];
  systemd.services.karakeep-web.wants = [ "pocket-id-clients.service" ];
  systemd.services.karakeep-web.serviceConfig.EnvironmentFile = [
    "-${config.nic.sso.clients.karakeep.envFile}"
  ];

  nic.sso.clients.karakeep = {
    name = "Karakeep";
    callbackUrls = [ "${config.nic.services.karakeep.public.publicUrl}/api/auth/callback/custom" ];
    launchUrl = config.nic.services.karakeep.public.publicUrl;
    secretGroup = "karakeep";
    envVar = "OAUTH_CLIENT_SECRET";
  };
  systemd.services.karakeep-workers.after = [ "meilisearch.service" ];
  # One Node process (all queues, 140-180 MiB) plus the parse child capped above;
  # peaks were 840-936 MiB with the 512 MiB parser.
  systemd.services.karakeep-workers.serviceConfig.MemoryMax = "700M";

  # ── Socket-activated idle sleep (hosts/rpi5/lib/socket-activate.nix) ─────────────
  # The proxy on :8210 lazily starts karakeep-web on first connection and stops
  # the stack after idleSec. socketActivate clears the boot-time
  # wantedBy=multi-user.target on the realUnit and on each sleepWith worker,
  # rebinding them to karakeep-web's lifecycle (wantedBy + partOf). karakeep-init
  # is intentionally left on its default lifecycle: it's a RemainAfterExit oneshot
  # (~0 RAM) that must run at boot to generate /var/lib/karakeep/settings.env (a
  # persistent StateDirectory file) before the first wake.
  #
  # Behavior change to flag (like paperless): while asleep, a bookmark saved via
  # the extension/app first wakes the stack; the worker then crawls + AI-tags it
  # asynchronously.
  services.socketActivate.karakeep = {
    enable = true;
    realUnit = "karakeep-web.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString webPort}";
    idleSec = 600;
    readyProbe = {
      # Next.js cold start binds ~seconds after systemd marks the unit active.
      # /api/health is karakeep's health endpoint; confirmed against the live
      # backend during bring-up.
      url = "http://127.0.0.1:${toString webPort}/api/health";
      expectStatus = 200;
      timeoutSec = 60;
    };
    workers = {
      "karakeep-workers.service".policy = "sleepWith";
      "meilisearch.service".policy = "sleepWith";
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  # Karakeep keeps everything under /var/lib/karakeep on the SSD, outside
  # restic's /mnt/data scope — so it went unbacked from the day it landed.
  # Fixed by declaring it here.
  #
  # Meilisearch is a karakeep worker (sleepWith above), not a service of its
  # own, so it belongs to this registration. Its index is rebuildable from the
  # bookmarks in db.db and is deliberately not backed up.
  nic.services.karakeep = {
    backup = [ "unit" ];
    backupUnits = [ "karakeep-backup.service" ]; # backups.nix
    appUnits = [
      "karakeep-web.service"
      "karakeep-workers.service"
      "meilisearch.service"
    ];

    public = {
      order = 150; # row 4, kept and locked: Home Assistant, Beszel, here, Vaultwarden
      port = 3500;
      backend = "http://127.0.0.1:8210";
      tile = {
        name = "Karakeep";
        icon = "karakeep.svg";
        group = "Docs & media";
        description = "Bookmarks + read-later (AI-tagged)";
        # Stats via homepage-stats.py reading karakeep's SQLite read-only (no API
        # key, never wakes karakeep → preserves idle-sleep). NOT the native
        # `karakeep` widget, which would poll the API and keep it awake.
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/karakeep";
          refreshInterval = 3600000;
          mappings = [
            # `Favorites` was 0 of 15 bookmarks — the feature is simply not used, so
            # the field could only render 0. Untagged rather than "added this week",
            # which would also be 0: with 32 tags over 15 bookmarks this collection
            # is over-tagged, so what the tagger has NOT reached is the actionable
            # count.
            {
              field = "bookmarks";
              label = "Bookmarks";
              format = "number";
            }
            {
              field = "untagged";
              label = "Untagged";
              format = "number";
            }
            {
              field = "tags";
              label = "Tags";
              format = "number";
            }
          ];
        };
      };
    };
  };
}
