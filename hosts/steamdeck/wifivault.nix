# Vaultwarden "Wi-Fi" org <-> NetworkManager, every 30 min (pkgs/cli/wifivault): networks
# saved from Steam go to the vault, the vault's networks become profiles that autoconnect.
# Needs bootstrap.sh's polkit rule: NetworkManager otherwise refuses profile changes from
# deck outside the on-screen session. `wifivault` on PATH is the same wrapper.
{
  lib,
  pkgs,
  tailnetFqdn,
  ...
}:
let
  wrapper = pkgs.writeShellApplication {
    name = "wifivault";
    runtimeInputs = [ pkgs.age ];
    text = ''
      umask 077
      pw=$(mktemp)
      trap 'rm -f "$pw"' EXIT
      age -d -i "$HOME/.ssh/id_ed25519" ${../../shared/wifivault-password.age} >"$pw"
      export WIFIVAULT_SERVER=https://${tailnetFqdn}/vaultwarden WIFIVAULT_EMAIL=nsimon+wifi@pm.me
      export WIFIVAULT_PASSWORD_FILE=$pw
      # nmcli is SteamOS's; /usr/bin is not on a user unit's PATH.
      PATH=$PATH:/usr/bin ${lib.getExe pkgs.wifivault} "$@"
    '';
  };
in
{
  home.packages = [ wrapper ];

  systemd.user.services.wifivault = {
    Unit.Description = "Sync Wi-Fi networks with Vaultwarden";
    Service = {
      Type = "oneshot";
      ExecStart = "${lib.getExe wrapper} sync";
    };
  };
  systemd.user.timers.wifivault = {
    Unit.Description = "Sync Wi-Fi networks with Vaultwarden every 30 min";
    Timer = {
      OnBootSec = "2min";
      OnUnitActiveSec = "30min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
