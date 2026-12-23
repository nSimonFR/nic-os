# nic-rom-sync: the games of this machine's RomM collection, on disk and in Steam.
# README: "Adding a game". RomM's side: hosts/rpi5/media/romm.nix.
{ lib, pkgs, ... }:
let
  romSync = pkgs.writers.writePython3Bin "nic-rom-sync" {
    libraries = [ pkgs.python3Packages.aiohttp ];
    flakeIgnore = [
      "E203"
      "E501"
      "W503"
    ]; # treefmt formats with black (88 columns)
    makeWrapperArgs = [
      "--set-default"
      "ROM_SYNC_SERVER"
      "https://rpi5.gate-mintaka.ts.net:3720"
      "--set-default"
      "ROM_SYNC_MACHINE"
      "deck"
    ];
  } (builtins.readFile ./rom-sync.py);
in
{
  home.packages = [ romSync ];

  systemd.user.services.nic-rom-sync = {
    Unit.Description = "Download this machine's RomM games and add them to Steam";
    Service = {
      Type = "oneshot";
      ExecStart = lib.getExe romSync;
      Nice = 19;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "3h"; # a first sync is tens of GB
    };
  };
  systemd.user.timers.nic-rom-sync = {
    Unit.Description = "Check this machine's RomM collection";
    Timer = {
      OnStartupSec = "1min";
      OnUnitInactiveSec = "2min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
