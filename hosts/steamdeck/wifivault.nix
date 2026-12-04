# Wi-Fi networks saved from Steam <-> Vaultwarden (shared/wifivault-home.nix); vault networks
# become NetworkManager profiles that autoconnect. Needs bootstrap.sh's polkit rule (4c).
{ tailnetFqdn, ... }:
{
  imports = [ ../../shared/wifivault-home.nix ];
  nic.wifivault = {
    enable = true;
    server = "https://${tailnetFqdn}/vaultwarden";
    identity = "/home/deck/.ssh/id_ed25519";
  };
}
