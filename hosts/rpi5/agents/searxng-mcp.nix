# SearXNG search as a Streamable HTTP MCP server (ihor-sokoliuk/mcp-searxng), for
# Aperture's `searxng` connector (aperture-sync.nix). Socket-activated: 0 at rest.
# No authentication, like searxng itself: tailnet-only. `web_url_read` refuses
# private/internal URLs (MCP_HTTP_ALLOW_PRIVATE_URLS stays unset).
{ unstablePkgs, ... }:
let
  internalPort = 13362; # 13360 is tuwunel
in
{
  nic.mcpServers.searxng = {
    description = "SearXNG MCP server (Streamable HTTP)";
    inherit internalPort;
    proxyPort = 8400;
    publicPort = 3950;
    order = 177;
    command = "${unstablePkgs.mcp-searxng}/bin/mcp-searxng";
    environment = {
      # searxng's socket-activate proxy (searxng.nix): a search wakes it.
      SEARXNG_URL = "http://127.0.0.1:8380";
      MCP_HTTP_HOST = "127.0.0.1";
      MCP_HTTP_PORT = toString internalPort;
      MCP_HTTP_STATELESS = "true";
    };
    backupNote = "stateless — queries searxng live";
  };
}
