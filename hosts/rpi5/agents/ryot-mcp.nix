# hosts/rpi5/agents/ryot-mcp.nix
#
# Ryot (workouts, wishlist, measurements) as a Streamable HTTP MCP server
# (nicos_scripts.ryot_mcp), for Aperture's `ryot` connector (aperture-sync.nix).
# Socket-activated: 0 at rest. Bearer token from mcp-tokens.service; the Ryot API key
# comes from ryot-bootstrap's api.env and calls go to Ryot's own socket proxy.
{ lib, pkgs, ... }:
let
  internalPort = 13376;
  proxyPort = 8510;
  server = pkgs.nicos-scripts.slim {
    name = "ryot-mcp-http";
    module = "ryot_mcp";
    function = "main_http";
    files = [
      "mcpstdio.py"
      "ryot.py"
      "ryot_mcp.py"
    ];
  };
in
{
  systemd.services.ryot-mcp = {
    description = "Ryot MCP server (Streamable HTTP)";
    after = [
      "network-online.target"
      "mcp-tokens.service"
      "ryot-bootstrap.service"
    ];
    wants = [ "network-online.target" ];
    requires = [ "mcp-tokens.service" ];
    environment = {
      RYOT_MCP_HOST = "127.0.0.1";
      RYOT_MCP_PORT = toString internalPort;
      RYOT_URL = "http://127.0.0.1:13350";
    };
    serviceConfig = {
      ExecStart = lib.getExe server;
      DynamicUser = true;
      SupplementaryGroups = [ "ryot-api" ];
      EnvironmentFile = "/var/lib/ryot-v2/secrets/api.env";
      LoadCredential = [ "token:/var/lib/mcp-tokens/ryot" ];
      Restart = "on-failure";
      RestartSec = "10s";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
    };
  };

  services.socketActivate.ryot-mcp = {
    enable = true;
    realUnit = "ryot-mcp.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString internalPort}";
    idleSec = 600;
    readyProbe.url = "http://127.0.0.1:${toString internalPort}/health";
  };

  nic.services.ryot-mcp = {
    backup = [ "none" ];
    backupNote = "stateless — the data lives in Ryot";
    public = {
      order = 188;
      port = 4170;
      backend = "http://127.0.0.1:${toString proxyPort}";
      funnel = false;
      authenticated = true;
    };
  };
}
