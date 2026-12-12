{
  lib,
  username,
  ...
}:
{
  # Headless Steam Big Picture session (gamescope) for Steam Remote Play through the Steam
  # Link app when nobody is at the screen. Started at boot; while it runs beast never
  # auto-powers off (non-greeter login).
  #   start: ssh beast sudo systemctl start steam-remote
  #   stop:  ssh beast sudo systemctl stop steam-remote   (stays off until the next boot)
  # Headless at the Steam Deck's 1280x800: the stream matches the Deck, and the physical
  # screen and greeter are left alone. Don't also run Steam in a desktop login meanwhile.
  # Agents can see it with: XDG_RUNTIME_DIR=/run/user/1000 gamescopectl screenshot /tmp/x.png
  systemd.services.steam-remote = {
    description = "Headless Steam Big Picture session for remote play";
    wantedBy = [ "multi-user.target" ];
    after = [
      "systemd-user-sessions.service"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    environment = {
      # mkForce: the systemd module already defines PATH (from `path`), a plain value conflicts.
      PATH = lib.mkForce "/run/wrappers/bin:/run/current-system/sw/bin";
      XDG_SESSION_TYPE = "wayland";
      XDG_SESSION_CLASS = "user";
    };
    serviceConfig = {
      User = username;
      # A logind session, so the user manager (pipewire, dbus) runs for its lifetime.
      PAMName = "login";
      # gamescope segfaults when Steam exits (seen 2026-12-11); come back up.
      Restart = "on-failure";
      RestartSec = 10;
      StandardOutput = "journal";
      StandardError = "journal";
      ExecStart = "/run/current-system/sw/bin/gamescope --backend headless -W 1280 -H 800 -w 1280 -h 800 -r 60 --steam -- steam -tenfoot -pipewire-dmabuf";
    };
  };
}
