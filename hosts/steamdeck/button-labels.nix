# The printed A, B, X, Y press the same letter in every emulator. README: "Emulation".
{ lib, pkgs, ... }:
{
  systemd.user.services.nic-button-labels = {
    Unit.Description = "Match the emulators' A, B, X, Y to the Deck's";
    Service = {
      Type = "oneshot";
      ExecStart = "${lib.getExe pkgs.python3} ${./button-labels.py}";
      Nice = 10;
    };
  };
  # Emulators, their menus and RetroDECK's updates and resets all rewrite the maps.
  systemd.user.timers.nic-button-labels = {
    Unit.Description = "Re-check the emulators' buttons";
    Timer = {
      OnStartupSec = "1min";
      OnUnitActiveSec = "5min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
