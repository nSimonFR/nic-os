# KDE Connect for the Mac: KDE's notarized release DMG (nixpkgs only builds it for Linux).
# Clipboard sync with beast and the Deck: shared/kdeconnect-home.nix.
# no-renovate: KDE builds the macOS DMG for some releases only; bump by hand from the macOS
# link on https://kdeconnect.kde.org/download.html, then the hash.
{
  lib,
  stdenvNoCC,
  fetchurl,
  undmg,
}:
stdenvNoCC.mkDerivation rec {
  pname = "kdeconnect-mac";
  version = "26.08.2";

  src = fetchurl {
    url = "https://download.kde.org/stable/release-service/${version}/macos/kdeconnect-kde-macos-clang-arm64.dmg";
    hash = "sha256-HGMo/KNjryKbSLI4cXqxdnR7BrV3FOK7looEHDjO0VM=";
  };

  nativeBuildInputs = [ undmg ];
  sourceRoot = ".";

  # Any rewrite of the bundle breaks its signature.
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/Applications
    cp -R "KDE Connect.app" $out/Applications/
    runHook postInstall
  '';

  meta = {
    description = "KDE Connect (KDE's macOS release build)";
    homepage = "https://kdeconnect.kde.org";
    license = lib.licenses.gpl2Plus;
    platforms = [ "aarch64-darwin" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
