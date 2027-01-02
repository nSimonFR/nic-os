{
  config,
  pkgs,
  lib,
  pgHost,
  pgPort,
  redisHost,
  redisPort,
  apertureUrl,
  tailnetFqdn,
  telegramChatId,
  tileStat,
  ...
}:
let
  # externalPort: where Tailscale Serve (→ :3333) and the socket-activate
  # proxy listen. backendPort: Sure's Puma binds here behind the proxy.
  externalPort = 13334;
  backendPort = 13335;
  sureOidcCallback = "${config.nic.services.sure.public.publicUrl}/auth/openid_connect/callback";

  # rootVhostPort: the nginx vhost that gives Sure an origin of its own, where
  # the app sits at the root (see the vhost below). rootServePort: the tailnet
  # HTTPS port Tailscale Serve binds in front of it.
  rootVhostPort = 8093;
  rootServePort = 3850;

  # Headers both proxying locations on that vhost forward. The Host is the
  # LITERAL origin — not $host (which drops the port) and not $http_host
  # (client-controlled, which gixy fails the build on). Rails builds
  # request.base_url from it, and the browser's Origin header carries the port,
  # so without it every POST — starting with the login — would fail Rails' CSRF
  # origin check. Only tailscaled reaches this socket, and it only ever forwards
  # this one origin.
  fwdToSure = ''
    proxy_set_header Host ${tailnetFqdn}:${toString rootServePort};
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto https;
  '';

  # Route Sure's assistant/merchant-detection LLM calls through tiny-llm-gate
  # on :4001 (which then fans out to codex-proxy or Ollama). These ENVs take
  # precedence over any DB `Setting.openai_*` — see Provider::Registry#openai.
  # Setting them here also avoids the hosting-settings UI accidentally
  # overwriting the route when the admin page is saved.
  sureLlmEnv = {
    OPENAI_URI_BASE = "${apertureUrl}/v1/";
    # Luna is the codex tier for bulk extraction. On real auto_categorize batches it matched the
    # flagship tier (63/80, 100% valid JSON, 2026-09-21), which burnt the ChatGPT plan's quota;
    # local gemma4 failed JSON validation 55-80% of the time.
    # The tier suffix matters (upstream rejects `gpt-5.5-mini` on a ChatGPT account), and so does
    # `openai/`: Aperture resolves a bare `gpt-6-luna` to `asale/gpt-6-luna`, which answers 402.
    OPENAI_MODEL = "openai/gpt-6-luna";
    OPENAI_ACCESS_TOKEN = "unused"; # real auth lives in the gate's codex OAuth
    # The 2048 default leaves only 1280 input tokens, but the auto_categorize
    # prompt (full category list) needs ~1352 → categories were never assigned.
    # gpt-5.6 has ample context; 8192 gives 7424 input budget.
    LLM_CONTEXT_WINDOW = "8192";
  };
in
{
  # ── for-sure: Swile + Sumeria + DVF property value, Lunchflow API
  # Single service on port 8340; Sure connects to http://127.0.0.1:8340/api/v1
  services.sumeria-mitm = {
    enable = true;
    tokenFileGroup = "for-sure";
  };

  services.for-sure = {
    enable = true;
    port = 8340;
    apiKeyFile = "/run/agenix/for-sure-api-key";
    swile.accountName = "Swile";
    sumeria.tokenFile = config.services.sumeria-mitm.tokenFile;
    dvf.propertyFile = config.age.secrets.for-sure-dvf-property.path;

    # for-sure's only Telegram alerts: Sumeria tokens expired (401) or token
    # file missing — i.e. the MITM needs a fresh capture from the phone.
    telegram.botTokenFile = config.age.secrets.telegram-bot-token.path;
    telegram.chatId = toString telegramChatId;
  };

  # ── PostgreSQL: sure_production database + sure_user ──────────────────────
  nic.pgRole.sure = {
    db = "sure_production";
    user = "sure_user";
    passwordFile = "/run/agenix/sure-pg-password";
    description = "Set sure_user PostgreSQL password";
  };

  # ── Sure application (native Nix, via sure-nix flake) ─────────────────────
  services.sure = {
    enable = true;
    port = backendPort;
    environmentFile = "/run/agenix/sure-app-env";
    databaseUrl = "postgresql://sure_user@${pgHost}/sure_production";
    redisUrl = "redis://${redisHost}:${toString redisPort}/2";
    # Off: a daily "was used" event per feature to upstream's PostHog, with the visitor's IP. Also
    # hides the in-app feedback survey.
    settings.POSTHOG_FEEDBACK_ENABLED = "false";
    # Optional source patches from sure-nix, enabled here:
    # - auto-categorize-skip-transfers: the AI labelled Livret A moves "Investment Contributions".
    # - coinstats-balance-holdings-fallback: keep wallets at their last holdings instead of $0
    #   when CoinStats' free credits run out (nSimonFR/sure-nix#17).
    # - editable-linked-transaction-date: upstream locks the date of imported entries, in the UI
    #   only (nSimonFR/sure-nix#18).
    patchFlags = {
      auto-categorize-skip-transfers = true;
      coinstats-balance-holdings-fallback = true;
      editable-linked-transaction-date = true;
    };
  };

  # ── Socket-activated idle sleep (hosts/rpi5/lib/socket-activate.nix) ──────────
  # Sure is the heaviest tier in the migration (~480 MB combined RSS for
  # web + worker). Rails cold start is ~30s → readyProbe against /up
  # (Rails 7.1+ health check) is required.
  #
  # The jobs live in sure-web and sleep with it.
  services.socketActivate.sure = {
    enable = true;
    realUnit = "sure-web.service";
    listen = [ "127.0.0.1:${toString externalPort}" ];
    backend = "127.0.0.1:${toString backendPort}";
    idleSec = 600;
    readyProbe = {
      # App mounts under /sure (Rack::URLMap, keyed on RAILS_RELATIVE_URL_ROOT
      # set on sure-web below), so the root /up now 404s — probe /sure/up.
      url = "http://127.0.0.1:${toString backendPort}/sure/up";
      expectStatus = 200;
      timeoutSec = 60;
    };
  };

  # The API spec, for Hermes' sure skill to query with jq. Sure serves it at /api-docs only in
  # development; this one tracks the deployed version.
  environment.etc."sure/openapi.json".source =
    pkgs.runCommand "sure-openapi.json" { nativeBuildInputs = [ pkgs.yq-go ]; }
      ''
        yq -o=json '.' ${config.services.sure.package}/share/sure/docs/api/openapi.yaml > $out
      '';

  systemd.services.sure-drain-keepalive = {
    # Sidekiq lives in sure-web, which stops after idleSec without a connection, whatever is
    # queued: ~950 jobs sat stuck for 8 days (2026-09). While a queue is non-empty, this sends
    # one request per idle window, which restarts the proxy's idle timer.
    description = "Hold Sure awake while Sidekiq has queued work";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.nicos-scripts}/bin/sure-drain-keepalive";
      Environment = [
        "REDIS_CLI_BIN=${pkgs.redis}/bin/redis-cli"
        "CURL_BIN=${pkgs.curl}/bin/curl"
        "WAKE_URL=http://127.0.0.1:${toString externalPort}/sure/up"
      ];
    };
  };
  systemd.timers.sure-drain-keepalive = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3m";
      # Must stay comfortably inside idleSec (600s) or the proxy exits between
      # pokes and the hold does not hold.
      OnUnitActiveSec = "4m";
    };
  };

  # Sure's daily sync of every connection (SyncAllJob, 13:50 in its settings) is a cron tick of
  # the Sidekiq inside sure-web: missed while Sure sleeps, and never caught up. The banks then
  # refreshed only when someone opened Sure (Société Générale: nothing from 2026-12-22 to
  # 2027-01-02). Wake it just before; idleSec outlasts the sync (~3 min). Move this along with
  # the setting.
  systemd.services.sure-daily-sync-wake = {
    description = "Wake Sure before its 13:50 daily sync";
    serviceConfig.Type = "oneshot";
    script = ''
      ${pkgs.curl}/bin/curl -fsS -o /dev/null --max-time 90 --retry 3 --retry-delay 10 \
        --retry-all-errors http://127.0.0.1:${toString externalPort}/sure/up
    '';
  };
  systemd.timers.sure-daily-sync-wake = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 13:46:00 Europe/Paris";
      AccuracySec = "10s";
      Persistent = false;
    };
  };

  # ── Sure memory optimizations ──────────────────────────────────────────────
  # Keep Sidekiq small and limit glibc malloc arenas to curb RSS on a 4 GB RPi5.
  # jemalloc as Dawarich runs it (its upstream module preloads it). An earlier
  # test saw higher RSS, with YJIT on; YJIT is off now. Before, on glibc:
  # ~410 MiB RAM+swap for the web process alone (2026-12-02).
  systemd.services.sure-web.serviceConfig.EnvironmentFile = lib.mkForce [
    config.services.sure.environmentFile
    config.age.secrets.sure-mcp-env.path
    "-${config.nic.sso.clients.sure.envFile}" # OIDC_CLIENT_SECRET
  ];
  # Sidekiq runs inside sure-web's Puma: one Ruby process instead of two
  # (2026-12-02: web ~410 MiB + worker ~420 MiB RAM+swap).
  systemd.services.sure-worker.enable = false;
  systemd.services.sure-web.serviceConfig.ExecStart =
    lib.mkForce "${config.services.sure.package}/bin/sure-web -C ${./sure-puma-embedded.rb}";
  systemd.services.sure-web.after = [ "pocket-id-clients.service" ];
  systemd.services.sure-web.wants = [ "pocket-id-clients.service" ];

  # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix). link_only: an
  # unknown identity must prove the existing account's password once, then is
  # linked; no account is ever created from SSO. Password login stays on.
  nic.sso.clients.sure = {
    name = "Sure";
    allowedGroups = [ "family" ]; # Alfie too
    callbackUrls = [ sureOidcCallback ];
    launchUrl = config.nic.services.sure.public.publicUrl;
    secretGroup = config.services.sure.group;
    envVar = "OIDC_CLIENT_SECRET";
  };
  systemd.services.sure-web.environment = {
    WEB_CONCURRENCY = "0"; # single-process Puma (no forked workers) — saves ~80 MB on RPi5
    MALLOC_ARENA_MAX = "2";
    LD_PRELOAD = "${pkgs.jemalloc}/lib/libjemalloc.so";
    RUBY_YJIT_ENABLE = "0";
    # Serve under /sure on the 443 path-mux (front-proxy.nix). sure-nix's
    # config.ru mounts the app via Rack::URLMap when this is set, so redirects
    # and path-helpers prefix /sure (assets already do via relative_url_root).
    # The proxy passes /sure through UNCHANGED — URLMap does the internal strip.
    RAILS_RELATIVE_URL_ROOT = "/sure";

    OIDC_ISSUER = config.nic.sso.issuer;
    OIDC_CLIENT_ID = "sure";
    OIDC_REDIRECT_URI = sureOidcCallback;
    OIDC_BUTTON_LABEL = "Pocket ID";
    AUTH_JIT_MODE = "link_only";

    # Three job threads (1 default + 1 per AI capsule; v2026.12.31 adds ai_chat). They share
    # the GVL with Puma: a bank sync or an AI batch slows page loads meanwhile.
    PUMA_MAX_THREADS = "2";
    SIDEKIQ_EMBEDDED_CONCURRENCY = "1";
    RAILS_AI_MAX_THREADS = "1";
    RAILS_MAX_THREADS = "5"; # the DB pool: 2 Puma + 3 Sidekiq threads
  }
  // sureLlmEnv;

  # sure-setup (migrations) must run after the password is set
  systemd.services.sure-setup = {
    after = [ "sure-pg-setup.service" ];
    requires = [ "sure-pg-setup.service" ];
  };

  # Sure at an origin root, tailnet-only, for clients that ignore the /sure sub-path of the 443
  # mux: the desktop app drops the path from the URL you type, and ActionCable connects to a
  # root-absolute /cable. Everything is forwarded with /sure prepended, except /up.
  services.nginx.virtualHosts."sure-root" = {
    listen = [
      {
        addr = "127.0.0.1";
        port = rootVhostPort;
        ssl = false;
      }
    ];

    # Relative Location headers on the redirect below — otherwise nginx builds
    # it from its own listen socket and leaks http://127.0.0.1:8093.
    extraConfig = ''
      absolute_redirect off;
    '';

    locations = {
      # Answered here rather than proxied to Sure's own /sure/up. The desktop app
      # gives the health check 6 seconds (ureq timeout in
      # commands.rs::check_server) while a socket-activated cold start is ~30s, so
      # a real probe would fail every time Sure had idled out — which is most of
      # the time (idleSec=600). Nothing else lives on this origin, so "this origin
      # is Sure" is the whole question being asked; the answer does not depend on
      # Puma being awake. The navigation that follows wakes it like any other
      # request.
      "= /up" = {
        extraConfig = ''
          default_type text/plain;
          return 200 "OK\n";
        '';
      };

      # Where the desktop app navigates once the check passes. A redirect rather
      # than a proxy so the webview's address bar, and everything it resolves
      # relative to it, agree with the /sure prefix Rails emits.
      "= /" = {
        return = "301 /sure/";
      };

      # Everything a root-assuming client asks for (/sessions/new, /api/v1/…,
      # /cable, /auth/…), re-rooted under /sure. The trailing slash on both sides
      # is what does it: nginx swaps the matched "/" for "/sure/". Longest-prefix
      # wins, so anything already carrying the prefix takes the block below and is
      # never doubled up.
      "/" = {
        proxyPass = "http://127.0.0.1:${toString externalPort}/sure/";
        proxyWebsockets = true; # /cable
        extraConfig = fwdToSure;
      };

      # Same pass-through as the 443 mux — Rack::URLMap does the SCRIPT_NAME
      # strip itself, so /sure goes to the socket-activate port UNCHANGED and
      # every link Rails emits (all /sure-prefixed) lands back here.
      "/sure" = {
        proxyPass = "http://127.0.0.1:${toString externalPort}";
        proxyWebsockets = true;
        extraConfig = fwdToSure;
      };
    };
  };

  # ── Sumeria token → Sure sync trigger ──────────────────────────────────────
  # When the MITM captures new Sumeria tokens (file changes), automatically
  # trigger a Sure sync so balances/transactions update without manual action.
  # The MITM addon only writes on actual token change (not every request),
  # so this fires at most once per ~3h token rotation.
  systemd.paths.sumeria-sync-trigger = {
    description = "Watch Sumeria token file for changes";
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathModified = config.services.sumeria-mitm.tokenFile;
  };

  systemd.services.sumeria-sync-trigger = {
    description = "Trigger Sure sync after Sumeria token refresh";
    after = [ "sure-web.service" ];
    # The jobs run inside sure-web.
    requires = [ "sure-web.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = config.services.sure.user;
      Group = config.services.sure.group;
      WorkingDirectory = "${config.services.sure.package}/share/sure";
      EnvironmentFile = config.services.sure.environmentFile;
      # The script below waits for the sync to actually finish, which is well
      # past systemd's 90s default for a oneshot. Must exceed the in-script
      # deadline, or systemd would SIGTERM us mid-import — the exact failure
      # this unit is being fixed for.
      TimeoutStartSec = "20min";
    };
    environment = {
      RAILS_ENV = "production";
      DATABASE_URL = config.services.sure.databaseUrl;
      REDIS_URL = config.services.sure.redisUrl;
      BUNDLE_FORCE_RUBY_PLATFORM = "1";
      HOME = config.services.sure.dataDir;
    };
    # This oneshot holds sure-web and its Sidekiq worker up, so it must outlive the sync: exiting
    # early killed the import mid-way, with the Sync still marked `completed` and rows missing.
    # `Sync.incomplete` also covers the child Account syncs. Bounded so a stuck sync can't pin the
    # services up.
    script = ''
      echo "[sumeria-sync] Sumeria tokens changed, triggering Sure sync..."
      ${config.services.sure.package}/bin/sure-rails runner '
        LunchflowItem.find_each { |item| item.sync_later }
        deadline = Time.current + 15.minutes
        # `rails runner` leaves the ActiveRecord query cache ENABLED, so polling
        # the same relation returns the first result for the life of the process
        # — the loop would never observe the sync finishing and would always run
        # to the deadline, pinning the heavy services up. Must be uncached.
        still_running = -> { Sync.uncached { Sync.incomplete.exists? } }
        sleep 2 while still_running.call && Time.current < deadline
        if still_running.call
          warn "[sumeria-sync] deadline reached with syncs still running"
        else
          puts "[sumeria-sync] all syncs complete"
        end
      '
      echo "[sumeria-sync] Done"
    '';
  };

  # The root origin (the vhost above). A registration of its own because
  # `public` is one-per-service and Sure's is the 443 mux entry — this is a
  # second route to the same app, not a second app. No tile: the Sure tile
  # already links to it, and the dashboard is read in a browser, where the mux
  # URL is the right one (it works from outside the tailnet; this does not).
  nic.services.sure-root = {
    backup = [ "none" ];
    backupNote = "stateless — an nginx vhost; the app's state is registered on nic.services.sure";

    public = {
      order = 11; # untiled; sits with sure (10), before wealthfolio (20)
      port = rootServePort;
      backend = "http://127.0.0.1:${toString rootVhostPort}";
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.sure = {
    backup = [ "postgres" ];
    postgresDatabases = [ "sure_production" ];
    appUnits = [ "sure-web.service" ];

    # Passed through the path-mux UNCHANGED (no prefix strip): config.ru mounts
    # the app under RAILS_RELATIVE_URL_ROOT=/sure via Rack::URLMap, which does the
    # SCRIPT_NAME strip itself. Backend is the socket-activate port, so a request
    # wakes Puma.
    public = {
      order = 10;
      port = 443;
      backend = "http://127.0.0.1:13334";
      proxied = true;
      authenticated = true;
      muxPath = "/sure";
      tile = {
        name = "Sure";
        icon = "maybe.svg";
        group = "Finance";
        description = "Personal finance";
        # Each value carries its second figure in brackets: cash (outside the Livret A),
        # spent (left of the budget), food (left of the envelope). Net worth is on the
        # Wealthfolio tile, which also models the flat and the mortgage.
        stats = {
          key = "sure";
          fields = [
            (tileStat "cash" "Cash" "text")
            (tileStat "spend" "Spent" "text")
            (tileStat "food" "Food" "text")
          ];
        };
      };
    };
  };
}
