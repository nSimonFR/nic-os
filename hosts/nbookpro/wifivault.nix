# Saved Wi-Fi networks <-> Vaultwarden (shared/wifivault-home.nix). First bulk export:
# `wifivault mac-export` from Terminal, "Always Allow" on each keychain dialog.
{ config, tailnetFqdn, ... }:
{
  imports = [ ../../shared/wifivault-home.nix ];
  nic.wifivault = {
    enable = true;
    server = "https://${tailnetFqdn}/vaultwarden";
    identity = builtins.head config.age.identityPaths;
  };
}
