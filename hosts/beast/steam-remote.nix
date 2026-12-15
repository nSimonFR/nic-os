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

  # Sound of the headless session goes to a silent sink, not to the desk headset (the
  # default sink). The sink is a node owned by pw-cli: it exists only while this unit runs.
  # During a stream Steam makes its own steam-streaming-playback the default and records
  # its monitor, then puts the previous default (this sink) back. Once the unit stops the
  # configured default names a missing node and WirePlumber falls back to the one before
  # it (the headset), so a Hyprland login gets its sound back.
  silentSink = "steam-remote-silent";
  start = pkgs.writeShellScript "steam-remote-start" ''
    export XDG_RUNTIME_DIR=''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
    ${pkgs.pipewire}/bin/pw-cli -m create-node adapter '{ factory.name=support.null-audio-sink node.name=${silentSink} node.description="Steam Remote (silent)" media.class=Audio/Sink audio.position=[ FL FR ] }' >/dev/null &
    # WirePlumber's default metadata may not exist yet right after the session opens.
    for _ in $(seq 40); do
      ${pkgs.wireplumber}/bin/wpctl inspect @DEFAULT_AUDIO_SINK@ >/dev/null 2>&1 && break
      sleep 0.5
    done
    ${pkgs.pipewire}/bin/pw-metadata -n default 0 default.configured.audio.sink '{"name":"${silentSink}"}' Spa:String:JSON >/dev/null || true
    exec /run/current-system/sw/bin/gamescope --backend headless -W 1280 -H 800 -w 1280 -h 800 -r 60 --steam -- steam -tenfoot -pipewire-dmabuf
  '';
in
{
  # Headless Steam Big Picture session (gamescope) for Steam Remote Play through the Steam
  # Link app when nobody is at the screen. Started at boot; while it runs beast never
  # auto-powers off (non-greeter login).
  #   start: ssh beast sudo systemctl start steam-remote
  #   stop:  ssh beast sudo systemctl stop steam-remote   (stays off until the next boot)
  # Headless at the Steam Deck's 1280x800: the stream matches the Deck, and the physical
  # screen and greeter are left alone.
  # Agents can see it with: XDG_RUNTIME_DIR=/run/user/1000 gamescopectl screenshot /tmp/x.png
  # Off while Hyprland runs: its Steam opens every pad on beast through Steam Input, so a
  # desk game (vodka, a desktop Steam) loses them. steam-remote-yield below stops it when
  # hyprland-session.target starts and starts it again when the target stops; the
  # ExecCondition below refuses any other start while Hyprland runs.
  # 2026-12-15: two auto-upgrades (11:17, 11:47) started it under a logged-in Hyprland; its
  # gamescope then segfaulted in the NVIDIA driver (createScratchResources) at every start,
  # every 11 s for 2.5 h (721 core dumps) beside a running GTA VI, until a GPU hang and reset.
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
