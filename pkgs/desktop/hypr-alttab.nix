# hypr-alttab: Windows-style Alt+Tab switcher with live previews for Hyprland.
# Consumer: hosts/beast/home.nix (bound to Super+Tab in dotfiles/hypr/hyprland.lua).
{
  lib,
  stdenv,
  fetchFromGitHub,
  gobject-introspection,
  gtk-layer-shell,
  gtk3,
  pkg-config,
  python3,
  wayland,
  wayland-scanner,
  wrapGAppsHook3,
}:

let
  python = python3.withPackages (ps: [
    ps.pycairo
    ps.pygobject3
  ]);
in
stdenv.mkDerivation rec {
  pname = "hypr-alttab";
  # no-renovate: no releases or tags, pinned to a commit.
  version = "0-unstable-2026-12-08";

  src = fetchFromGitHub {
    name = "${pname}-${version}-source";
    owner = "theElandor";
    repo = "hypr-alttab";
    rev = "ca11266e409eb6c9c765b79299b46fefb6e5d338";
    hash = "sha256-bjtsnTWYcYMjYcsxl449Diy66ECa2pIQ1sWYYQ+o0sI=";
  };

  # Hyprland 0.57 with a Lua config rejects the legacy `focuswindow address:` syntax.
  patches = [ ./hypr-alttab-lua-dispatch.patch ];

  nativeBuildInputs = [
    gobject-introspection
    pkg-config
    wayland-scanner
    wrapGAppsHook3
  ];
  buildInputs = [
    gtk-layer-shell
    gtk3
    wayland
  ];

  # Upstream shebangs (/usr/bin/python3, env python3) have no PyGObject on NixOS.
  installPhase = ''
    sed -i '1s|.*|#!${python}/bin/python3|' hypr-alttab hypr-alttab-ctl
    install -Dm755 build/hypr-alttab-capture hypr-alttab hypr-alttab-ctl -t $out/bin
  '';

  meta = {
    description = "Windows-style Alt+Tab switcher with live window previews for Hyprland";
    license = lib.licenses.mit;
    mainProgram = "hypr-alttab-ctl";
  };
}
