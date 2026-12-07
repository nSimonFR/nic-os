{
  lib,
  stdenvNoCC,
  fetchurl,
}:
# mtg-mcp — MCP server for Magic: The Gathering / Commander (Scryfall search,
# pricing, rulings, legality, deck validation, Moxfield/Archidekt import, EDHREC).
# All public data, no auth. Upstream ships static Go binaries, so we install those
# rather than buildGoModule (no vendorHash, no Go toolchain).
#
# Served to Aperture by hosts/rpi5/agents/mcp-bridges.nix. Renovate bumps `version`;
# scripts/nix-fix-hashes.py refreshes every per-platform hash.
let
  # renovate: datasource=github-releases depName=nathanmartins/mtg-mcp extractVersion=^v(?<version>.+)$
  version = "3.2.2";
  assets = {
    aarch64-darwin = {
      asset = "Darwin_arm64";
      hash = "sha256-rq2fnegRPqDxChUKwpwRWH8L7tU5EBwrV7i6Fu1Ebxc=";
    };
    x86_64-darwin = {
      asset = "Darwin_x86_64";
      hash = "sha256-OeBUERYsPI8Eh3VHofcsj7gIiZQT7gjlHqniADk7pno=";
    };
    aarch64-linux = {
      asset = "Linux_arm64";
      hash = "sha256-0bqCuSss13ZFN1OXI+FYfPL9QbmvoGqYYMPpmTeEkCc=";
    };
    x86_64-linux = {
      asset = "Linux_x86_64";
      hash = "sha256-lK+dqRFUaPdq3iF/IcR+U7CffaliXnxOolpaHHCkA/8=";
    };
  };
  inherit (stdenvNoCC.hostPlatform) system;
  target = assets.${system} or (throw "mtg-mcp: no release asset for ${system}");
in
stdenvNoCC.mkDerivation {
  pname = "mtg-mcp";
  inherit version;

  src = fetchurl {
    # fetchurl names itself after the URL's basename, and this asset's basename
    # carries the platform but NOT the version — so all four hashes would key on
    # a constant name and a stale one would silently reuse the old binary.
    # See "Fixed-output names" in pkgs/README.md.
    name = "mtg-mcp-${version}-${target.asset}.tar.gz";
    url = "https://github.com/nathanmartins/mtg-mcp/releases/download/v${version}/mtg-mcp_${target.asset}.tar.gz";
    inherit (target) hash;
  };

  sourceRoot = ".";
  dontConfigure = true;
  dontBuild = true;
  installPhase = "install -Dm755 mtg-mcp $out/bin/mtg-mcp";

  meta = {
    description = "MCP server for Magic: The Gathering Commander (Scryfall, decks, rules)";
    homepage = "https://github.com/nathanmartins/mtg-mcp";
    license = lib.licenses.mit;
    mainProgram = "mtg-mcp";
    platforms = lib.attrNames assets;
  };
}
