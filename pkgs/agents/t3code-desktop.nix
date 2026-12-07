# no-renovate: follows t3code.nix's version; .github/workflows/t3code-fork-release.yml pins the hashes.
# The T3 Code desktop app, same version as ./t3code.nix (a server and app on
# different versions lose their sessions over T3 Connect).
#
# darwin-arm64 (the Mac): the nSimonFR-ai/t3code `-issues.N` release, the
# official app with its server and web client rebuilt from the same release plus
# the fork's small changes (its spec.md). Build it with T3 Connect's public
# config (T3CODE_RELAY_URL, T3CODE_CLERK_PUBLISHABLE_KEY,
# T3CODE_CLERK_JWT_TEMPLATE, T3CODE_CLERK_CLI_OAUTH_CLIENT_ID) or the app runs
# with T3 Connect off. Ad-hoc signed and without app-update.yml, so it never
# updates itself back to the official build. Same bundle id as the official app,
# whose copy in /Applications has to go: both would share one data folder.
#
# x86_64-linux (beast): the same release's AppImage, upstream's with the fork's
# server swapped in (scripts/t3code-fork/repack-appimage.mjs). The app starts
# its own server and refuses a T3 home that another server
# (hosts/beast/t3code.nix) already owns, so it keeps its data in ~/.t3-gui and
# pairs with the running server from there.
{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
  unzip,
  appimageTools,
  makeWrapper,
  t3code,
}:
let
  pname = "t3code-desktop";
  inherit (t3code) version;
  sources = {
    darwin-arm64 = {
      url = "https://github.com/nSimonFR-ai/t3code/releases/download/v${version}-issues.1/T3-Code-${version}-issues-darwin-arm64.zip";
      hash = "sha256-t9ERO8Wuh1B2WxbaY8leFoWO3ooz/Dq91Ofllmz31hc=";
    };
    linux-x64 = {
      url = "https://github.com/nSimonFR-ai/t3code/releases/download/v${version}-issues.1/T3-Code-${version}-issues-x86_64.AppImage";
      hash = "sha256-ST/zFKEU7MIhp8Ks5dTKALRd/qO/t4T6g3b6v9lFgrQ=";
    };
  };
  meta = {
    description = "T3 Code desktop app";
    homepage = "https://github.com/pingdotgg/t3code";
    license = lib.licenses.mit;
    platforms = [
      "aarch64-darwin"
      "x86_64-linux"
    ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };

  darwin = stdenvNoCC.mkDerivation {
    inherit pname version meta;

    src = fetchurl {
      inherit (sources.darwin-arm64) url hash;
    };

    nativeBuildInputs = [ unzip ];
    sourceRoot = ".";

    # Any rewrite of the bundle breaks its signature.
    dontFixup = true;

    installPhase = ''
      runHook preInstall
      mkdir -p $out/Applications
      cp -R ./*.app $out/Applications/
      runHook postInstall
    '';
  };

  linux =
    let
      src = fetchurl {
        name = "${pname}-${version}.AppImage";
        inherit (sources.linux-x64) url hash;
      };
      extracted = appimageTools.extract { inherit pname version src; };
    in
    appimageTools.wrapType2 {
      inherit
        pname
        version
        src
        meta
        ;

      nativeBuildInputs = [ makeWrapper ];
      extraInstallCommands = ''
        # The app writes its own t3code:// handler entry; without this it points at
        # the extracted binary, which only runs inside the FHS wrapper.
        # --password-store: Electron falls back to plain text (safeStorage
        # unavailable, so no saved environments) on desktops it doesn't know, e.g. Hyprland.
        wrapProgram $out/bin/${pname} \
          --set T3CODE_DESKTOP_LAUNCHER_PATH $out/bin/${pname} \
          --run 'export T3CODE_HOME="''${T3CODE_HOME:-$HOME/.t3-gui}"' \
          --add-flags --ozone-platform-hint=auto \
          --add-flags --password-store=gnome-libsecret

        install -Dm444 ${extracted}/t3code.desktop $out/share/applications/${pname}.desktop
        substituteInPlace $out/share/applications/${pname}.desktop \
          --replace-fail "Exec=AppRun" "Exec=$out/bin/${pname}" \
          --replace-fail "Name=T3 Code (Beta)" "Name=T3 Code"
        cp -r ${extracted}/usr/share/icons $out/share/icons
      '';
    };
in
if stdenv.hostPlatform.isDarwin then darwin else linux
