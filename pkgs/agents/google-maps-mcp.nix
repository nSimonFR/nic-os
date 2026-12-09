# google-maps-mcp (github.com/cablate/mcp-google-map, MIT): Google Maps Platform tools
# (Places search and details, geocoding, directions, timezone…) over MCP. Replaces the
# goplaces CLI and the OSM maps skill. Served by hosts/rpi5/agents/mcp-bridges.nix.
# ⚠ HASH: after a version bump set both hashes to lib.fakeHash, build once, paste the `got:`.
{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
}:
buildNpmPackage (finalAttrs: {
  pname = "google-maps-mcp";
  # no-renovate: 0.0.x moves fast and a bump needs a new npmDepsHash
  version = "0.0.69";

  src = fetchFromGitHub {
    owner = "cablate";
    repo = "mcp-google-map";
    tag = "v${finalAttrs.version}";
    hash = "sha256-UozzZVhNA/mFA0k5bPAOzfbvBUFVDAKQHOUx03RMhs4=";
  };

  npmDepsHash = "sha256-jgtxLw2UZbuhTwmkMKO2jFAwX1xn3ZDF+aHPvQIwak0=";

  meta = {
    description = "Google Maps Platform MCP server (places, geocoding, directions)";
    homepage = "https://github.com/cablate/mcp-google-map";
    license = lib.licenses.mit;
    mainProgram = "mcp-google-map";
  };
})
