# hosts/rpi5/agents/ryot-mcp.nix
#
# Ryot (workouts, wishlist, measurements) as a Streamable HTTP MCP server
# (nicos_scripts.ryot_mcp), for Aperture's `ryot` connector (aperture-sync.nix).
# Socket-activated: 0 at rest. Bearer token from mcp-tokens.service; the Ryot API key
# comes from ryot-bootstrap's api.env and calls go to Ryot's own socket proxy.
{ lib, pkgs, ... }:
let
  internalPort = 13376;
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
  nic.mcpServers.ryot = {
    description = "Ryot MCP server (Streamable HTTP)";
    inherit internalPort;
    proxyPort = 8510;
    publicPort = 4170;
    order = 188;
    token = true;
    command = lib.getExe server;
    environment = {
      RYOT_MCP_HOST = "127.0.0.1";
      RYOT_MCP_PORT = toString internalPort;
      RYOT_URL = "http://127.0.0.1:13350";
    };
    serviceConfig = {
      SupplementaryGroups = [ "ryot-api" ];
      EnvironmentFile = "/var/lib/ryot-v2/secrets/api.env";
    };
    backupNote = "stateless — the data lives in Ryot";
  };

  # Only ordered after it: a failed bootstrap keeps the key already written.
  systemd.services.ryot-mcp.after = [ "ryot-bootstrap.service" ];
}
