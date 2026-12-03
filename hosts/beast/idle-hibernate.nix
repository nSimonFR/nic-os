# beast hibernates once nothing has used it for an hour, whatever brought it up.
# hypridle only acts inside a logged-in Hyprland session; after WOL, the power
# button or a reset beast sits at the greeter and nothing else would put it down.
# The rpi5's beast-wake only sets or clears the keep-awake flag; beast-idle-alert
# (rpi5) stays as the backstop if this ever stops working.
{ pkgs, ... }:
let
  check = pkgs.writeShellApplication {
    name = "beast-idle-hibernate";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gawk
      gnugrep
      jq
      procps
      systemd
    ];
    # t3-live-threads and nvidia-smi come from the system profile.
    text = ''
      export PATH=$PATH:/run/current-system/sw/bin
    ''
    + builtins.readFile ./idle-hibernate.sh;
  };
in
{
  systemd.services.beast-idle-hibernate = {
    description = "Hibernate beast after an hour unused";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${check}/bin/beast-idle-hibernate";
    };
  };
  # The idle clock must restart on resume: otherwise the hours spent hibernated
  # count as idle and the first check after a WOL puts it straight back down.
  powerManagement.resumeCommands = "date +%s > /run/beast-idle-hibernate.last-busy";

  systemd.timers.beast-idle-hibernate = {
    description = "Check every 10 min whether beast is idle";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "10min";
    };
  };
}
