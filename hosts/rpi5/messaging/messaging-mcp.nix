# Nico's bridged chats (nicos_scripts.messaging.mcp) as a Streamable HTTP MCP
# server, for Aperture's `messaging` connector (agents/aperture-sync.nix).
# Bearer-protected (lib/mcp-server.nix). Socket-activated.
{
  lib,
  pkgs,
  tailnetFqdn,
  ...
}:
let
  internalPort = 13364;
  server = pkgs.nicos-scripts.slim {
    name = "messaging-mcp";
    module = "messaging.mcp";
    files = [
      "mcpstdio.py"
      "messaging"
    ];
  };
in
{
  nic.mcpServers.messaging = {
    description = "Messaging MCP server (Streamable HTTP)";
    inherit internalPort;
    proxyPort = 8420;
    publicPort = 4060;
    order = 180;
    token = true;
    command = lib.getExe server;
    environment = {
      MATRIX_USER_ID = "@nico:${tailnetFqdn}";
      MESSAGING_MCP_HOST = "127.0.0.1";
      MESSAGING_MCP_PORT = toString internalPort;
    };
    # Reads the double-puppet token (bridges.nix).
    serviceConfig.SupplementaryGroups = [ "matrix-mcp" ];
    backupNote = "stateless — reads the Matrix homeserver live";
  };
}
