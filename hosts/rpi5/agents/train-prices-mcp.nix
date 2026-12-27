# hosts/rpi5/agents/train-prices-mcp.nix
#
# Live train prices (nicos_scripts.trains) as a Streamable HTTP MCP server, for
# Aperture's `trains` connector (aperture-sync.nix). Socket-activated: 0 at rest.
# No authentication — public fare data — and tailnet-only.
{ lib, pkgs, ... }:
let
  internalPort = 13358;
  server = pkgs.nicos-scripts.slim {
    name = "train-prices-mcp-http";
    module = "trains.mcp";
    function = "main_http";
    files = [
      "mcpstdio.py"
      "trains"
    ];
    deps = ps: [ ps.beautifulsoup4 ];
  };
in
{
  nic.mcpServers.train-prices = {
    description = "Train prices MCP server (Streamable HTTP)";
    inherit internalPort;
    proxyPort = 8360;
    publicPort = 3930;
    order = 175;
    command = lib.getExe server;
    environment = {
      TRAINS_MCP_HOST = "127.0.0.1";
      TRAINS_MCP_PORT = toString internalPort;
    };
    backupNote = "stateless — fares are fetched live";
  };
}
