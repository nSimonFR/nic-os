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
# A third, aperture-codemode-direct, sits behind Aperture instead of in front of it: it holds
# the sleepy apps' connectors (`direct` in aperture-sync.nix) and serves each at /direct/<id>
# from a tool list saved on disk, so Aperture's hourly re-list no longer boots the app. Tailnet
# face for Aperture, bearer token from mcp-tokens.service; it alone holds those apps' secrets.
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
  directInternalPort = 13372;
  directProxyPort = 8482;
  chatgptResource = "${config.nic.services.aperture-codemode-chatgpt.public.publicUrl}/mcp";

  baseEnv = {
    APERTURE_MCP_URL = "${apertureUrl}/v1/mcp";
    CODEMODE_EXCLUDE = lib.concatStringsSep "," (import ../../../shared/aperture-send-tools.nix);
    CODEMODE_HTTP_HOST = "127.0.0.1";
    # Readable by the agents (nsimon, in the group) when debugging a run.
    CODEMODE_LOG = "/var/lib/aperture-codemode/calls.jsonl";
    CODEMODE_LOG_MODE = "640";
  };
  serviceConfig = {
    ExecStart = lib.getExe pkgs.aperture-codemode;
    # Not the agents' user: the connector secrets (aperture-sync.nix) stay out of their reach.
    User = "aperture-codemode";
    Group = "aperture-codemode";
    StateDirectory = "aperture-codemode";
    StateDirectoryMode = "0750";
    Restart = "on-failure";
    RestartSec = "10s";
    NoNewPrivileges = true;
    PrivateTmp = true;
    ProtectSystem = "strict";
    ProtectHome = true;
  };
in
{
  users.users.aperture-codemode = {
    isSystemUser = true;
    group = "aperture-codemode";
  };
  users.groups.aperture-codemode.members = [ username ];

  systemd.services.aperture-codemode = {
    description = "Code Mode MCP server over Aperture, shared by the Pi's agents";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = baseEnv // {
      # Claude Code sees the excluded tools and asks Nico before each call; Hermes does not.
      CODEMODE_ASK_CLIENTS = "claude-code";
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
    backupNote = "stateless — a rotating debug log";
  };

  systemd.services.aperture-codemode-chatgpt = {
    description = "Code Mode MCP server over Aperture for ChatGPT on the web (OAuth, funneled)";
    after = [
      "network-online.target"
      "pocket-id.service"
    ];
    wants = [ "network-online.target" ];
    environment = removeAttrs baseEnv [ "CODEMODE_EXCLUDE" ] // {
      CODEMODE_HTTP_PORT = toString chatgptInternalPort;
      # nginx (front-proxy.nix) forwards the public Host.
      CODEMODE_HTTP_ALLOWED_HOSTS = tailnetFqdn;
      CODEMODE_HTTP_CLIENT = "chatgpt";
      # ChatGPT runs `execute` without asking, so the server asks: starting or changing
      # anything in T3 Code, the tools other agents don't see at all (sending, sharing,
      # deleting) and those of aperture-ask-tools.nix wait for Nico's answer in the chat and
      # fail without it.
      CODEMODE_ASK = "t3";
      CODEMODE_ASK_TOOLS = lib.concatStringsSep "," (
        import ../../../shared/aperture-send-tools.nix ++ import ../../../shared/aperture-ask-tools.nix
      );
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
    };
    inherit serviceConfig;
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

  systemd.services.aperture-codemode-direct = {
    description = "Sleepy apps' MCP connectors for Aperture, tool lists served from disk";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment = {
      CODEMODE_SERVE = "direct";
      CODEMODE_HTTP_HOST = "127.0.0.1";
      CODEMODE_HTTP_PORT = toString directInternalPort;
    };
    inherit serviceConfig;
  };

  services.socketActivate.aperture-codemode-direct = {
    enable = true;
    realUnit = "aperture-codemode-direct.service";
    listen = [ "127.0.0.1:${toString directProxyPort}" ];
    backend = "127.0.0.1:${toString directInternalPort}";
    idleSec = 900;
    readyProbe.url = "http://127.0.0.1:${toString directInternalPort}/health";
  };

  nic.mcpTokens = [ "codemode-direct" ];

  nic.services.aperture-codemode-direct = {
    backup = [ "none" ];
    backupNote = "stateless — the connectors' tool lists, in aperture-codemode's state (re-fetched)";
    public = {
      order = 353;
      port = 4130;
      backend = "http://127.0.0.1:${toString directProxyPort}";
      funnel = false;
      authenticated = true; # bearer token on every request (mcp-tokens.service)
    };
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
