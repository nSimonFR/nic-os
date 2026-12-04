{
  lib,
  stdenvNoCC,
  fetchurl,
}:
# computer-use-linux — MCP server + CLI that drives a Wayland/X11 desktop (screenshots via
# grim, pointer via /dev/uinput, windows via hyprctl). Upstream ships a static musl
# binary, so no patching. Consumer: hosts/beast/computer-use.nix.
let
  # renovate: datasource=github-releases depName=agent-sh/computer-use-linux extractVersion=^v(?<version>.+)$
  version = "0.7.67";
in
stdenvNoCC.mkDerivation {
  pname = "computer-use-linux";
  inherit version;

  src = fetchurl {
    name = "computer-use-linux-${version}-x86_64-musl";
    url = "https://github.com/agent-sh/computer-use-linux/releases/download/v${version}/computer-use-linux-x86_64-unknown-linux-musl";
    hash = "sha256-F/NfNtk7vWIFR31UIKq1b4w/usfw+kExQisa6O3oUro=";
  };

  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;
  installPhase = "install -Dm755 $src $out/bin/computer-use-linux";

  meta = {
    description = "Linux desktop control for AI agents over MCP (AT-SPI, screenshots, uinput)";
    homepage = "https://github.com/agent-sh/computer-use-linux";
    license = lib.licenses.mit;
    mainProgram = "computer-use-linux";
    platforms = [ "x86_64-linux" ];
  };
}
