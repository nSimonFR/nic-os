{
  config,
  lib,
  pkgs,
  username,
  ...
}:
let
  # Exit 0 (start) unless the user's Hyprland session target is active with no job pending.
  # Checked at every start, whoever asks: a nixos switch starts this inactive multi-user unit
  # again, and steam-remote-yield only stops it when the target starts. At logout the yield's
  # start runs while the target is still active with its stop job queued: that one goes ahead.
  # No user manager (boot) or any error: start.
  noHyprland = pkgs.writeShellScript "steam-remote-no-hyprland" ''
    state=$(${config.systemd.package}/bin/systemctl --user -M ${username}@ show -P ActiveState -P Job hyprland-session.target) || exit 0
    [ "$state" != active ]
  '';

  # Silent default sink, alive only with this unit (pw-cli owns it): keeps the headless
  # session off the headset. Streams use Steam's own sink; once stopped, WirePlumber
  # falls back to the previous default.
  silentSink = "steam-remote-silent";
  start = pkgs.writeShellScript "steam-remote-start" ''
    export XDG_RUNTIME_DIR=''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
    ${pkgs.pipewire}/bin/pw-cli -m create-node adapter '{ factory.name=support.null-audio-sink node.name=${silentSink} node.description="Steam Remote (silent)" media.class=Audio/Sink audio.position=[ FL FR ] }' >/dev/null &
    # Wait for WirePlumber.
    for _ in $(seq 40); do
      ${pkgs.wireplumber}/bin/wpctl inspect @DEFAULT_AUDIO_SINK@ >/dev/null 2>&1 && break
      sleep 0.5
    done
    ${pkgs.pipewire}/bin/pw-metadata -n default 0 default.configured.audio.sink '{"name":"${silentSink}"}' Spa:String:JSON >/dev/null || true
    exec /run/current-system/sw/bin/gamescope --backend headless -W 1280 -H 800 -w 1280 -h 800 -r 60 --steam -- steam -tenfoot -pipewire-dmabuf
  '';
in
{
  # Headless Steam Big Picture session for the Steam Link app, at the Deck's 1280x800. Started
  # at boot; only a running game or network traffic keeps beast up (idle-hibernate.sh).
  #   ssh beast sudo systemctl start|stop steam-remote   (a stop lasts until the next boot)
  #   XDG_RUNTIME_DIR=/run/user/1000 gamescopectl screenshot /tmp/x.png
  # Never beside Hyprland: its Steam takes every pad through Steam Input, and gamescope
  # segfaults in the NVIDIA driver at each start (2026-12-15, ended in a GPU hang).
  # steam-remote-yield below stops and restarts it around the session; the ExecCondition
  # refuses any other start.
  systemd.services.steam-remote = {
    description = "Headless Steam Big Picture session for remote play";
    # A crash loop gives up (5 starts in 2 min); it can start again 2 min later, or at once
    # after `systemctl reset-failed steam-remote`. Skipped starts count too, and a start
    # refused by the limit is silent for the --no-block callers (yield, sunshine.nix).
    startLimitBurst = 5;
    startLimitIntervalSec = 120;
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
      # `+`: as root, which can ask the user's manager; a skipped start is not a failure.
      ExecCondition = "+${noHyprland}";
      ExecStart = "${start}";
    };
  };

  systemd.user.services.steam-remote-yield = {
    description = "Keep the headless Steam session off while Hyprland runs";
    wantedBy = [ "hyprland-session.target" ];
    partOf = [ "hyprland-session.target" ];
    after = [ "hyprland-session.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "/run/current-system/sw/bin/systemctl stop steam-remote.service";
      ExecStop = "/run/current-system/sw/bin/systemctl start --no-block steam-remote.service";
    };
  };

  # The user unit above drives the system unit without sudo.
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id === "org.freedesktop.systemd1.manage-units" &&
          action.lookup("unit") === "steam-remote.service" &&
          subject.user === "${username}") {
        return polkit.Result.YES;
      }
    });
  '';
}
