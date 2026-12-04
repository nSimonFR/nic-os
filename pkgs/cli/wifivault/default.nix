# wifivault: Wi-Fi passwords kept in sync between the Mac keychain, the Deck's
# NetworkManager and the Vaultwarden "Wi-Fi" org (hosts/{nbookpro,steamdeck}/wifivault.nix).
{ python3Packages }:
python3Packages.buildPythonApplication {
  pname = "wifivault";
  version = "0.1.0";
  format = "other";
  dontUnpack = true;
  dependencies = with python3Packages; [
    cryptography
    argon2-cffi # Argon2id accounts
  ];
  installPhase = "install -Dm755 ${./wifivault.py} $out/bin/wifivault";
  meta.mainProgram = "wifivault";
}
