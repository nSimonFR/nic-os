# GameCube ports and Wiimotes follow the connected controllers (by physical name; Deck only when alone).
{ lib, pkgs, ... }:
let
  padOrder = pkgs.writers.writePython3Bin "nic-dolphin-pad-order" {
    flakeIgnore = [
      "E501"
      "W503"
    ];
  } (builtins.readFile ./dolphin-pad-order.py);
in
{
  systemd.user.services.nic-dolphin-pad-order = {
    Unit = {
      Description = "Map Dolphin's GameCube ports to the connected controllers";
      StartLimitIntervalSec = 0;
    };
    Service = {
      Type = "oneshot";
      ExecStart = lib.getExe padOrder;
    };
  };
  systemd.user.paths.nic-dolphin-pad-order = {
    Unit.Description = "Watch for a controller (dis)connect";
    Path.PathChanged = [
      "/dev/input"
      "%h/.local/share/Steam/config/virtualgamepadinfo.txt"
    ];
    Install.WantedBy = [ "paths.target" ];
  };
}
