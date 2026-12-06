# The T3 Code desktop app for beast: upstream's x86_64 AppImage, as is (the
# nSimonFR-ai fork only builds the Mac app and the rpi5 server).
# Same version as ./t3code.nix, which beast's server runs (one Renovate PR bumps
# both): the app and a server on different versions lose sessions over T3 Connect.
#
# The app starts its own server and refuses a T3 home that another server
# (hosts/beast/t3code.nix) already owns, so it keeps its data in ~/.t3-gui and
# pairs with the running server from there.
{
  appimageTools,
  fetchurl,
  makeWrapper,
}:
let
  pname = "t3code-gui";
  # renovate: datasource=github-releases depName=pingdotgg/t3code extractVersion=^v(?<version>.+)$
  version = "0.1.11";
  src = fetchurl {
    name = "${pname}-${version}.AppImage";
    url = "https://github.com/pingdotgg/t3code/releases/download/v${version}/T3-Code-x86_64.AppImage";
    hash = "sha256-i6oGp7uqP3KdaUZvshHtcAbWpuTYALns2s2DH9FoaxQ=";
  };
  extracted = appimageTools.extract { inherit pname version src; };
in
appimageTools.wrapType2 {
  inherit pname version src;

  nativeBuildInputs = [ makeWrapper ];
  extraInstallCommands = ''
    wrapProgram $out/bin/${pname} \
      --run 'export T3CODE_HOME="''${T3CODE_HOME:-$HOME/.t3-gui}"' \
      --add-flags --ozone-platform-hint=auto

    install -Dm444 ${extracted}/t3code.desktop $out/share/applications/${pname}.desktop
    substituteInPlace $out/share/applications/${pname}.desktop \
      --replace-fail "Exec=AppRun" "Exec=$out/bin/${pname}" \
      --replace-fail "Name=T3 Code (Beta)" "Name=T3 Code"
    cp -r ${extracted}/usr/share/icons $out/share/icons
  '';

  meta = {
    description = "T3 Code desktop app (upstream AppImage)";
    homepage = "https://github.com/pingdotgg/t3code";
    mainProgram = "t3code-gui";
    platforms = [ "x86_64-linux" ];
  };
}
