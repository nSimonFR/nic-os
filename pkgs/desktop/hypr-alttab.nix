# hypr-alttab — Windows-style Alt+Tab switcher with live previews for Hyprland.
# Python/GTK3 layer-shell daemon plus a small C capture helper
# (hyprland-toplevel-export-v1).
#
# Consumer: hosts/beast/home.nix (bound to Super+Tab in dotfiles/hypr/hyprland.lua).
{
  lib,
  stdenv,
  fetchFromGitHub,
  gobject-introspection,
  gtk-layer-shell,
  gtk3,
  makeWrapper,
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

  nativeBuildInputs = [
    gobject-introspection
    makeWrapper
    pkg-config
    wayland-scanner
    wrapGAppsHook3
  ];
  buildInputs = [
    gtk-layer-shell
    gtk3
    wayland
  ];

  dontWrapGApps = true;

  installPhase = ''
    runHook preInstall

    install -Dm755 build/hypr-alttab-capture $out/bin/hypr-alttab-capture
    install -Dm755 hypr-alttab $out/bin/hypr-alttab
    install -Dm755 hypr-alttab-ctl $out/bin/hypr-alttab-ctl
    # ctl is `#!/usr/bin/python3 -S`, which NixOS lacks; the daemon needs PyGObject.
    substituteInPlace $out/bin/hypr-alttab-ctl \
      --replace-fail '#!/usr/bin/python3 -S' '#!${python}/bin/python3 -S'
    substituteInPlace $out/bin/hypr-alttab \
      --replace-fail '#!/usr/bin/env python3' '#!${python}/bin/python3'

    runHook postInstall
  '';

  # The daemon looks for the capture helper on PATH.
  postFixup = ''
    wrapProgram $out/bin/hypr-alttab "''${gappsWrapperArgs[@]}" --prefix PATH : $out/bin
  '';

  meta = {
    description = "Windows-style Alt+Tab switcher with live window previews for Hyprland";
    homepage = "https://github.com/theElandor/hypr-alttab";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "hypr-alttab-ctl";
  };
}
