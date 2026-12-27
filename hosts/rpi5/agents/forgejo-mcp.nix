# Forgejo as a Streamable HTTP MCP server, for Aperture's `forgejo` connector
# (aperture-sync.nix). Passthrough auth: each request's bearer is the caller's
# own Forgejo token, so this unit holds none. Socket-activated: 0 at rest.
{ unstablePkgs, tailnetFqdn, ... }:
let
  internalPort = 13359;
  publicPort = 3940;
  # The socket-activate proxy in forgejo.nix: a request here wakes Forgejo.
  forgejoUrl = "http://127.0.0.1:3100";
in
{
  nic.mcpServers.forgejo = {
    description = "Forgejo MCP server (Streamable HTTP)";
    inherit internalPort publicPort;
    proxyPort = 8390;
    order = 176;
    # Every request needs a Forgejo token.
    authenticated = true;
    # Exits at start unless Forgejo answers /api/v1/version.
    command = toString [
      "${unstablePkgs.forgejo-mcp}/bin/forgejo-mcp"
      "-t http"
      "-host 127.0.0.1"
      "-http-port ${toString internalPort}"
      "-url ${forgejoUrl}"
      # Tailscale Serve keeps the tailnet Host; anything else is a 403.
      "-allowed-hosts ${tailnetFqdn}:${toString publicPort},${tailnetFqdn}"
    ];
    # No unauthenticated route: a 401 means it is up. Covers waking Forgejo too.
    readyProbe = {
      expectStatus = 401;
      timeoutSec = 120;
    };
    backupNote = "stateless — proxies the Forgejo API";
  };
}
