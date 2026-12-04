# wifivault: Wi-Fi passwords kept in sync between devices through the Vaultwarden "Wi-Fi"
# org: macOS keychain, NetworkManager, iwd, and an Apple profile for phones.
# Modules: shared/wifivault-home.nix (Mac, Deck), shared/wifivault-nixos.nix (NixOS hosts).
{ python3Packages, testers }:
let
  wifivault = python3Packages.buildPythonApplication {
    pname = "wifivault";
    version = "0.2.0";
    format = "other";
    dontUnpack = true;
    dependencies = with python3Packages; [
      cryptography
      argon2-cffi # Argon2id accounts
    ];
    installPhase = "install -Dm755 ${./wifivault.py} $out/bin/wifivault";
    # nix build .#wifivault.tests.vm (needs KVM)
    passthru.tests.vm = testers.runNixOSTest (import ./test.nix { inherit wifivault; });
    meta.mainProgram = "wifivault";
  };
in
wifivault
