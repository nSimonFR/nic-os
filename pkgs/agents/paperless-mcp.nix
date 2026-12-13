# paperless-mcp (github.com/baruchiro/paperless-mcp, ISC): MCP server for the
# Paperless-ngx REST API, served to Aperture by hosts/rpi5/agents/mcp-bridges.nix.
# Source: the `paperless-mcp-src` input (pkgs/pins.nix); a tag bump moves npmDepsHash.
{
  lib,
  buildNpmPackage,
  nodejs_24,
}:
let
  pin = import ../pins.nix "paperless-mcp-src";
in
buildNpmPackage {
  pname = "paperless-mcp";
  inherit (pin) version src;
  nodejs = nodejs_24;
  npmDepsHash = "sha256-dwxhJEvh4q5zMT+oerrXPu7jicOTwzKyWUhrsJyVi9g=";
  # `prepack` packs a Claude Desktop extension; only `tsc` is needed.
  npmBuildScript = "build";
  npmPackFlags = [ "--ignore-scripts" ];
  meta = {
    description = "MCP server for Paperless-ngx";
    homepage = "https://github.com/baruchiro/paperless-mcp";
    license = lib.licenses.isc;
    mainProgram = "paperless-mcp";
  };
}
