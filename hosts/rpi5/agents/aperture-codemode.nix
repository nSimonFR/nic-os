# One Code Mode MCP server (pkgs/agents/aperture-codemode) shared by every agent on the
# Pi: Claude Code sessions (hosts/rpi5/home.nix) and Hermes (hermes/hermes.nix). As a
# stdio server each session started its own Node copy (~60 MiB each, five at once under
# T3); this is one process, one Aperture connection and one tool cache.
# Socket-activated: 0 at rest. Stateless HTTP, so an idle exit strands no client.
# Loopback-only; Aperture already trusts any process on this node (tailnet identity).
#
# A second instance, aperture-codemode-chatgpt, serves ChatGPT on the web (personal Plus
# account): ChatGPT's servers call it, so it sits on the public 443 funnel at /chatgpt-mcp/
# (front-proxy.nix) and every request needs a Pocket ID access token for the `chatgpt` client,
# which only `admins` (Nico) can get. Add it in ChatGPT: chatgpt.com/plugins → + → Add custom
# MCP server, URL `<publicUrl>/mcp`, OAuth with client id `chatgpt` and the secret
# from `nic.sso.clients.chatgpt.secretFile` (also in Vaultwarden, "Pocket ID chatgpt client").
#
# The ChatGPT instance also exposes T3 Code's own MCP tools as `t3_*` (launch, send, read,
# interrupt threads…): full agent control, so ChatGPT on Nico's account can run anything the
# agents can. T3 only accepts its MCP OAuth tokens (30 days, no refresh); a bearer session
# with subject `mcp-client` is one, so aperture-codemode-t3-token issues a 30-day one daily
# and revokes the previous. `t3 auth session list` shows it as `chatgpt-codemode`.
{
  config,
  lib,
  pkgs,
  apertureUrl,
  tailnetFqdn,
  username,
  ...
}:
let
  internalPort = 13370;
  proxyPort = 8480;
  chatgptInternalPort = 13371;
  chatgptProxyPort = 8481;
  chatgptMuxPath = "/chatgpt-mcp";
  chatgptResource = "${config.nic.services.aperture-codemode-chatgpt.public.publicUrl}/mcp";
  t3TokenFile = "/var/lib/aperture-codemode/t3-token";
  t3TokenLabel = "chatgpt-codemode";

  baseEnv = {
    APERTURE_MCP_URL = "${apertureUrl}/v1/mcp";
    CODEMODE_EXCLUDE = lib.concatStringsSep "," (import ../../../shared/aperture-send-tools.nix);
    CODEMODE_HTTP_HOST = "127.0.0.1";
    # Readable by the agents (nsimon) when debugging a run.
    CODEMODE_LOG = "/var/lib/aperture-codemode/calls.jsonl";
  };
  serviceConfig = {
    ExecStart = lib.getExe pkgs.aperture-codemode;
    User = username;
    StateDirectory = "aperture-codemode";
    StateDirectoryMode = "0700";
    Restart = "on-failure";
    RestartSec = "10s";
    NoNewPrivileges = true;
    PrivateTmp = true;
    ProtectSystem = "strict";
    ProtectHome = true;
  };
in
{
  systemd.services.aperture-codemode = {
    description = "Code Mode MCP server over Aperture, shared by the Pi's agents";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = baseEnv // {
      CODEMODE_HTTP_PORT = toString internalPort;
      # The proxy forwards the stream unchanged, so clients' Host names the proxy port.
      CODEMODE_HTTP_ALLOWED_HOSTS = "127.0.0.1:${toString proxyPort}";
    };
    inherit serviceConfig;
  };

  services.socketActivate.aperture-codemode = {
    enable = true;
    realUnit = "aperture-codemode.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString internalPort}";
    # Sessions start all day: a long idle window keeps the tool cache warm between them.
    idleSec = 1800;
    readyProbe.url = "http://127.0.0.1:${toString internalPort}/health";
  };

  nic.services.aperture-codemode = {
    backup = [ "none" ];
    backupNote = "stateless — calls.jsonl is a rotating debug log";
  };

  systemd.services.aperture-codemode-chatgpt = {
    description = "Code Mode MCP server over Aperture for ChatGPT on the web (OAuth, funneled)";
    after = [
      "network-online.target"
      "pocket-id.service"
      "aperture-codemode-t3-token.service"
    ];
    wants = [
      "network-online.target"
      "aperture-codemode-t3-token.service"
    ];
    environment = baseEnv // {
      CODEMODE_HTTP_PORT = toString chatgptInternalPort;
      # nginx (front-proxy.nix) forwards the public Host.
      CODEMODE_HTTP_ALLOWED_HOSTS = tailnetFqdn;
      CODEMODE_HTTP_CLIENT = "chatgpt";
      CODEMODE_OAUTH_ISSUER = config.nic.sso.issuer;
      # Without RFC 8707 `resource` the token is for the client; with it, for the URL.
      CODEMODE_OAUTH_AUDIENCE = "chatgpt,${chatgptResource}";
      CODEMODE_OAUTH_RESOURCE = chatgptResource;
      # Pocket ID's own listener: the issuer URL is this host's funnel.
      CODEMODE_OAUTH_JWKS_URL = "http://127.0.0.1:1411/.well-known/jwks.json";
      CODEMODE_OAUTH_ISSUER_URL = "http://127.0.0.1:1411";
      # ChatGPT's servers only call port 443: the token endpoint it is told about is
      # front-proxy.nix's 443 proxy to Pocket ID's, not :8443.
      CODEMODE_OAUTH_TOKEN_ENDPOINT = "${config.nic.services.aperture-codemode-chatgpt.public.publicUrl}/oauth/token";
      CODEMODE_T3_MCP_URL = "http://127.0.0.1:3773/mcp";
      CODEMODE_T3_TOKEN_FILE = t3TokenFile;
    };
    inherit serviceConfig;
  };

  # A fresh 30-day T3 MCP token every day; the server re-reads the file after a 401.
  systemd.services.aperture-codemode-t3-token = {
    description = "Issue the T3 MCP token of aperture-codemode-chatgpt";
    after = [ "t3code.service" ];
    path = [
      pkgs.t3code
      pkgs.jq
    ];
    environment.HOME = config.users.users.${username}.home;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = username;
      StateDirectory = "aperture-codemode";
      StateDirectoryMode = "0700";
      UMask = "0077";
    };
    script = ''
      new=$(t3 auth session issue --subject mcp-client \
        --scope orchestration:read --scope orchestration:operate \
        --ttl 30d --label ${t3TokenLabel} --json)
      id=$(jq -r .sessionId <<<"$new")
      jq -r .token <<<"$new" > ${t3TokenFile}.tmp
      mv ${t3TokenFile}.tmp ${t3TokenFile}
      t3 auth session list --json \
        | jq -r --arg id "$id" '.[] | select(.client.label == "${t3TokenLabel}" and .sessionId != $id) | .sessionId' \
        | while read -r old; do t3 auth session revoke "$old" >/dev/null; done
    '';
  };

  systemd.timers.aperture-codemode-t3-token = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };

  services.socketActivate.aperture-codemode-chatgpt = {
    enable = true;
    realUnit = "aperture-codemode-chatgpt.service";
    listen = [ "127.0.0.1:${toString chatgptProxyPort}" ];
    backend = "127.0.0.1:${toString chatgptInternalPort}";
    idleSec = 900;
    readyProbe.url = "http://127.0.0.1:${toString chatgptInternalPort}/health";
  };

  # Only Nico (admins) can get a token for this client. ChatGPT's redirect is the
  # stable one when the issuer returns `iss` (Pocket ID does), else per connector.
  nic.sso.clients.chatgpt = {
    name = "ChatGPT (MCP)";
    callbackUrls = [
      "https://chatgpt.com/connector_platform_oauth_redirect"
      "https://chatgpt.com/connector/oauth/*"
    ];
    apiResources = [ chatgptResource ];
    secretGroup = "root";
  };

  nic.services.aperture-codemode-chatgpt = {
    backup = [ "none" ];
    backupNote = "stateless — shares aperture-codemode's call log";
    public = {
      order = 352;
      port = 443;
      backend = "http://127.0.0.1:${toString chatgptProxyPort}";
      proxied = true;
      authenticated = true; # Pocket ID bearer token on every /mcp request
      muxPath = chatgptMuxPath;
    };
  };
}
