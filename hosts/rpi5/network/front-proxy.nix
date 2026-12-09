# front-proxy.nix — nginx path-mux on the single public 443 Tailscale Funnel.
#
# Tailscale Funnel only permits ports 443/8443/10000. To expose Nextcloud and Cyrus
# publicly without a port each, one Funnel on 443 points at this vhost, which routes
# by path:
#
#   tailscale funnel --https=443  →  127.0.0.1:8092 (this vhost)
#     /                 → 301 → /nextcloud/
#     /nextcloud/       → 127.0.0.1:8091/  (Nextcloud — prefix STRIPPED: NC routes at its
#                                            vhost root; overwritewebroot=/nextcloud only
#                                            rewrites the links NC generates)
#     /cyrus/           → 127.0.0.1:3456/  (Cyrus — prefix STRIPPED: cyrus mounts its
#                                            routes (/callback, /linear-webhook,
#                                            /github-webhook) at root and only knows its
#                                            public base via CYRUS_BASE_URL=…/cyrus, so
#                                            stripping /cyrus lands each at the right route)
#     /linear-t3/<name>/ → <mac>:<port>/ (linear-t3-relay on the Mac — prefix STRIPPED)
#     /.well-known/{caldav,carddav} → 301 → /nextcloud/remote.php/dav/  (DAV auto-discovery
#                                            lands at the domain root; redirect to Nextcloud)
#
# PWA manifests are a recurring trap on this vhost and are NOT fixable here. An app's
# web app manifest names its own `start_url`/`scope`/icon `src`s, and apps that assume
# they own the domain root hardcode "/" — so an installed home-screen app is scoped to,
# and launches at, whatever else lives at the root (usually Nextcloud), while its icons
# 404. Same for root-absolute `<link rel="manifest">`/`apple-touch-icon` hrefs and
# service-worker registrations. Rewriting those in nginx would mean sub_filter-ing each
# app's HTML and JSON, so every muxed app instead carries the fix in its own -nix flake,
# derived from the prefix it is already built with:
#   Sure      — sure-nix patches/base/pwa-relative-url-root.patch (root_path + a
#               `app-base-path` meta tag the service worker registration reads)
#   RxResume  — reactive-resume-nix package.nix postPatch (id/start_url/scope from
#               appBasePath; Vite already re-roots index.html's hrefs)
#   Nextcloud — nothing to do: overwritewebroot=/nextcloud already re-roots the manifest
#               the theming app generates.
# Cyrus is webhook-only and has no PWA surface. When adding a muxed app, check
# `curl -H 'Host: …' http://127.0.0.1:8092/<prefix>/` for a manifest link and follow it.
#
# Reuses the nginx instance the Nextcloud module already runs (no extra process).
# The funnel entry that targets :8092 is nic.services.front-proxy.public, declared below; Nextcloud +
# Cyrus entries carry `proxied = true` so tailscale-serve.nix emits no direct
# serve/funnel command for them — this vhost fronts them instead.
{ ... }:
let
  mac = import ../../../shared/nbookpro-tailnet.nix;
  macIp = mac.ip;
  # Headers every proxied location forwards. X-Forwarded-Proto=https is required so
  # Nextcloud (overwritecondaddr=^127\.0\.0\.1$, overwriteprotocol=https) generates
  # https links behind the TLS-terminating Tailscale Funnel.
  fwdHeaders = ''
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto https;
  '';
in
{
  services.nginx.virtualHosts."front-proxy" = {
    # Only vhost on this port; Tailscale terminates TLS and forwards plain HTTP here.
    listen = [
      {
        addr = "127.0.0.1";
        port = 8092;
        ssl = false;
      }
    ];

    # Emit relative Location headers on our `return 301`s. Otherwise nginx builds
    # absolute redirects from its own listen socket (http://<host>:8092/…), leaking
    # the internal port and downgrading to http. Relative headers let the browser
    # resolve against the original https://<host>/ request.
    extraConfig = ''
      absolute_redirect off;
    '';

    locations = {
      # Bare URL → Nextcloud (the main human-facing app on this funnel).
      "= /" = {
        return = "301 /nextcloud/";
      };

      # Nextcloud: trailing slashes on both location and proxyPass strip /nextcloud
      # before forwarding to NC's root vhost.
      "= /nextcloud" = {
        return = "301 /nextcloud/";
      };
      "/nextcloud/" = {
        proxyPass = "http://127.0.0.1:8091/";
        proxyWebsockets = true;
        extraConfig = ''
          ${fwdHeaders}
          client_max_body_size 10G;      # large file uploads
          proxy_request_buffering off;   # stream uploads rather than buffer to disk
          proxy_read_timeout 3600s;
          proxy_send_timeout 3600s;
        '';
      };

      # Cyrus: trailing slash on both strips /cyrus before forwarding. Cyrus's
      # Fastify server mounts /callback, /linear-webhook, /github-webhook at its
      # root, so /cyrus/linear-webhook → 3456/linear-webhook. proxyWebsockets in
      # case any endpoint upgrades (harmless otherwise).
      "= /cyrus" = {
        return = "301 /cyrus/";
      };
      "/cyrus/" = {
        proxyPass = "http://127.0.0.1:3456/";
        proxyWebsockets = true;
        extraConfig = fwdHeaders;
      };

      # Sure (Rails, socket-activated). UNLIKE Nextcloud/Cyrus this is passed
      # through UNCHANGED (no trailing-slash strip): sure-nix's config.ru mounts
      # the app under RAILS_RELATIVE_URL_ROOT=/sure via Rack::URLMap, which does
      # the internal SCRIPT_NAME strip itself. Proxy to the socket-activate port
      # (13334) so a request wakes Puma; readyProbe hits /sure/up.
      "/sure" = {
        proxyPass = "http://127.0.0.1:13334";
        proxyWebsockets = true;
        extraConfig = fwdHeaders;
      };

      # Reactive Resume (rxresu.me v5, socket-activated). Prefix STRIPPED (trailing
      # slash on both) — the server is root-native; the SPA is built with Vite
      # base=/rxresume/ so the browser requests everything under /rxresume/ (assets,
      # /api, /auth), and the server's browser-facing URLs (PDF/storage/share) carry
      # /rxresume via APP_URL. Proxy to the socket-activate port (13336) so a request
      # wakes the Node backend; readyProbe hits /api/health.
      "= /rxresume" = {
        return = "301 /rxresume/";
      };
      "/rxresume/" = {
        proxyPass = "http://127.0.0.1:13336/";
        proxyWebsockets = true;
        extraConfig = ''
          ${fwdHeaders}
          # Cold-wake (socket-activation) takes ~18s; give the first request
          # headroom over nginx's 60s default so it doesn't 504 (readyProbe=120s).
          # Also covers AI resume import: parsePdf is a non-streaming Anthropic
          # call (max_tokens 64000) that can run several minutes for a dense CV
          # under load — match tiny-llm-gate's 600s upstream
          # ResponseHeaderTimeout so the browser leg doesn't 504 before the
          # backend answers.
          proxy_read_timeout 600s;
          # The RR client (@orpc BatchLinkPlugin mode:"streaming") and the AI
          # chat stream responses via /api/rpc. oRPC also batches concurrent
          # dashboard queries into one text/event-stream response. With nginx's
          # default proxy_buffering, nginx withholds all bytes until the upstream
          # finishes: the initial dashboard draw hangs (empty resume list) and,
          # on a slow (~34s+) parse, the browser's stream reader sees nothing and
          # cancels ("context canceled" in tailscaled) → the import shows an error
          # even though the server created the resume. Disable buffering so SSE
          # framing/keepalive bytes reach the client live.
          proxy_buffering off;
          proxy_cache off;
          proxy_request_buffering off;
        '';
      };
      # RR v6's public résumé page links "Download PDF" to /api/resumes/<user>/<slug>/pdf
      # without the /rxresume base path (404 at the root). Send it back under the prefix.
      "/api/resumes/" = {
        return = "302 /rxresume$request_uri";
      };

      # linear-t3-relay runs on the Mac (it drives the local T3 server), one
      # instance per Linear workspace; the Mac's tailmux serves its ports on the
      # tailnet. Prefix STRIPPED: the relay mounts /linear/* at its root and
      # knows its public base only via BASE_URL=…/linear-t3/<name>. IP, not
      # MagicDNS name: nginx resolves names at start, so a sleeping Mac would
      # stop it from starting; this way only these paths 502.
      "/linear-t3/nsimon/" = {
        proxyPass = "http://${macIp}:${toString mac.serve.linear-t3-relay-nsimon.port}/";
        extraConfig = fwdHeaders;
      };
      "/linear-t3/work/" = {
        proxyPass = "http://${macIp}:${toString mac.serve.linear-t3-relay-work.port}/";
        extraConfig = fwdHeaders;
      };

      # Death Plan Switch (PHP-FPM). Prefix KEPT: its vhost serves /switch/* from
      # the package's share/ root, and the app builds its links from SCRIPT_NAME.
      "= /switch" = {
        return = "301 /switch/";
      };
      "/switch/" = {
        proxyPass = "http://127.0.0.1:8094";
        extraConfig = fwdHeaders;
      };

      # Vaultwarden (socket-activated). Prefix KEPT: DOMAIN=…/vaultwarden makes it
      # serve under the prefix. X-Client-IP feeds its login rate limit (IP_HEADER).
      "= /vaultwarden" = {
        return = "301 /vaultwarden/";
      };
      "/vaultwarden/" = {
        proxyPass = "http://127.0.0.1:8222";
        proxyWebsockets = true;
        extraConfig = ''
          ${fwdHeaders}
          proxy_set_header X-Client-IP $http_x_forwarded_for;
          client_max_body_size 525m;
        '';
      };
      # tailscaled sets Tailscale-Funnel-Request on funnel traffic only (and strips
      # a client-sent one), so this keeps the admin panel tailnet-only.
      "/vaultwarden/admin" = {
        proxyPass = "http://127.0.0.1:8222";
        extraConfig = ''
          if ($http_tailscale_funnel_request) { return 404; }
          ${fwdHeaders}
          proxy_set_header X-Client-IP $http_x_forwarded_for;
        '';
      };

      # Aperture Code Mode for ChatGPT on the web (agents/aperture-codemode.nix). Prefix
      # STRIPPED: the server answers /mcp and its OAuth metadata. It checks every /mcp
      # request's Pocket ID token itself. The RFC 9728 metadata URL inserts the path after
      # /.well-known, so that one is routed from the root too.
      "/chatgpt-mcp/" = {
        proxyPass = "http://127.0.0.1:8481/";
        extraConfig = ''
          ${fwdHeaders}
          proxy_read_timeout 180s; # an `execute` run may take its full 120 s
          proxy_buffering off;
        '';
      };
      "= /.well-known/oauth-protected-resource/chatgpt-mcp/mcp" = {
        proxyPass = "http://127.0.0.1:8481/.well-known/oauth-protected-resource";
        extraConfig = fwdHeaders;
      };
      # ChatGPT looks for the authorization server's metadata here, not at Pocket ID.
      "= /.well-known/oauth-authorization-server/chatgpt-mcp/mcp" = {
        proxyPass = "http://127.0.0.1:8481/.well-known/oauth-authorization-server";
        extraConfig = fwdHeaders;
      };
      # ChatGPT's servers never call :8443, so Pocket ID's token endpoint is also served here
      # (the metadata above points token_endpoint at it). Login itself stays on :8443.
      "= /chatgpt-mcp/oauth/token" = {
        proxyPass = "http://127.0.0.1:1411/api/oidc/token";
        extraConfig = fwdHeaders;
      };

      # CalDAV/CardDAV auto-discovery at the domain root → Nextcloud's DAV endpoint.
      "= /.well-known/caldav" = {
        return = "301 /nextcloud/remote.php/dav/";
      };
      "= /.well-known/carddav" = {
        return = "301 /nextcloud/remote.php/dav/";
      };
    };
  };

  # Every location above that proxies is claimed by a service's public.muxPath,
  # and lib/service-registration.nix asserts the pairing both ways. The pure
  # `return 301` redirects carry no proxyPass and need no entry.
  nic.frontProxy.unclaimed = [
    # Backend is the Mac, not a service on this host (see the locations above).
    "/linear-t3/nsimon/"
    "/linear-t3/work/"
    # RFC 9728 puts the resource path after /.well-known; aperture-codemode-chatgpt answers it.
    "= /.well-known/oauth-protected-resource/chatgpt-mcp/mcp"
    "= /.well-known/oauth-authorization-server/chatgpt-mcp/mcp"
    # Pocket ID's token endpoint on 443 for ChatGPT's servers.
    "= /chatgpt-mcp/oauth/token"
  ];

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.front-proxy = {
    backup = [ "none" ];
    backupNote = "stateless — this is an nginx vhost generated from the config above";

    # No tile: the mux is how other services are reached, not a destination.
    # This is the single public 443 funnel that fronts every `proxied` service.
    public = {
      order = 350;
      port = 443;
      backend = "http://127.0.0.1:8092";
      funnel = true;
      authenticated = true;
    };
  };
}
