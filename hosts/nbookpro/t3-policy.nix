# Shared T3 settings (shared/t3-policy.nix) for the desktop app's server. Read at
# startup only: quit and reopen T3 Code after a change.
{ lib, username, ... }:
let
  policy = builtins.toFile "t3code-policy.json" (
    builtins.toJSON (
      import ../../shared/t3-policy.nix {
        inherit lib;
        # The Mac's Home Manager profile (no per-user /etc/profiles here).
        apertureCodemode = "/Users/${username}/.nix-profile/bin/aperture-codemode";
      }
    )
  );
in
{
  system.activationScripts.postActivation.text = lib.mkAfter ''
    install -d -m 0755 "/Library/Application Support/T3Code"
    install -m 0644 ${policy} "/Library/Application Support/T3Code/policy.json"
  '';
}
