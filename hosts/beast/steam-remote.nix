{
  pkgs,
  username,
  ...
}:
{
  # On-demand Steam Big Picture session (gamescope) on tty1, for Steam Remote Play
  # through the Steam Link app when nobody is at the screen. Not started at boot.
  #   start: ssh beast sudo systemctl start steam-remote
  #   stop:  ssh beast sudo systemctl stop steam-remote   (the greeter comes back)
  # Starting it stops greetd (both want tty1 and the GPU); stopping it starts greetd again.
  systemd.services.steam-remote = {
    description = "Steam Big Picture session for remote play";
    conflicts = [ "greetd.service" ];
    after = [
      "greetd.service"
      "systemd-user-sessions.service"
    ];
    environment = {
      PATH = "/run/wrappers/bin:/run/current-system/sw/bin";
      XDG_SESSION_TYPE = "wayland";
      XDG_SESSION_CLASS = "user";
      XDG_VTNR = "1";
    };
    serviceConfig = {
      User = username;
      PAMName = "login";
      TTYPath = "/dev/tty1";
      StandardInput = "tty";
      StandardOutput = "journal";
      StandardError = "journal";
      ExecStartPre = "+${pkgs.kbd}/bin/chvt 1";
      ExecStart = "/run/current-system/sw/bin/steam-gamescope";
      # --no-block: a blocking start would wait on this unit's own stop job.
      ExecStopPost = "+${pkgs.systemd}/bin/systemctl --no-block start greetd.service";
    };
  };
}
