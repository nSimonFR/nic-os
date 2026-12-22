# EmuDeck's launchers run `git pull` on their backend at every game start; with no usable
# network, DNS stalls ~2 min per pull (two per launch) before the game starts.
# README: "Offline launches".
{ lib, pkgs, ... }:
let
  repo = "https://github.com/dragoonDorise/EmuDeck.git";
  update = pkgs.writeShellApplication {
    name = "nic-emudeck-backend-update";
    runtimeInputs = with pkgs; [
      coreutils
      git
    ];
    text = ''
      # Skips the redirect below; fails after 2 min at most when offline.
      export GIT_CONFIG_GLOBAL="$HOME/.gitconfig"
      cd "$HOME/.config/EmuDeck/backend"
      timeout 120 git pull --ff-only
    '';
  };
in
{
  # Refused at once (nothing listens on port 9), so a launch never waits for the network.
  xdg.configFile."git/config".text = ''
    [url "http://127.0.0.1:9/nic-os-offline/"]
    	insteadOf = ${repo}
  '';

  systemd.user.services.nic-emudeck-backend-update = {
    Unit.Description = "Update EmuDeck's backend (launchers no longer pull it)";
    Service = {
      Type = "oneshot";
      ExecStart = lib.getExe update;
    };
  };
  systemd.user.timers.nic-emudeck-backend-update = {
    Unit.Description = "Update EmuDeck's backend daily";
    Timer = {
      OnBootSec = "10min";
      OnCalendar = "daily";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
