# The homepage as the desktop wallpaper: a WebKit view on the layer-shell
# background layer (homepage_wallpaper.py). gtk4-layer-shell has to load before
# libwayland, hence LD_PRELOAD in the wrapper.
{
  lib,
  stdenvNoCC,
  python3,
  wrapGAppsHook4,
  gobject-introspection,
  gtk4,
  gtk4-layer-shell,
  webkitgtk_6_0,
  glib-networking,
}:
let
  python = python3.withPackages (p: [ p.pygobject3 ]);
in
stdenvNoCC.mkDerivation {
  pname = "homepage-wallpaper";
  version = "0.1.0";
  src = ./homepage_wallpaper.py;
  dontUnpack = true;

  nativeBuildInputs = [
    wrapGAppsHook4
    gobject-introspection
  ];
  buildInputs = [
    gtk4
    gtk4-layer-shell
    webkitgtk_6_0
    glib-networking
  ];

  installPhase = ''
    install -Dm755 $src $out/bin/homepage-wallpaper
    sed -i '1i #!${lib.getExe python}' $out/bin/homepage-wallpaper
  '';

  preFixup = ''
    gappsWrapperArgs+=(--prefix LD_PRELOAD : ${gtk4-layer-shell}/lib/libgtk4-layer-shell.so)
  '';

  meta.mainProgram = "homepage-wallpaper";
}
