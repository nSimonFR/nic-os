{
  config,
  lib,
  pkgs,
  username,
  ...
}:
let
  home = "/home/${username}";
  systemctl = "/run/current-system/sw/bin/systemctl";
  # Sunshine's command line from the module's user unit: its generated sunshine.conf and
  # apps.json. The unit itself is not started (autoStart = false): sway runs Sunshine.
  sunshine = config.systemd.user.services.sunshine.serviceConfig.ExecStart;
  # Any Sunshine of this user, whatever its store path (an old one after an upgrade).
  killSunshine = "${pkgs.procps}/bin/pkill -9 -u ${username} -f \"/bin/sunshine \"";
  # LD_LIBRARY_PATH: NVENC dlopens libcuda.so.1 from the driver ("Cannot load libcuda.so.1").
  swayConfig = pkgs.writeText "stream-session-sway.conf" ''
    output HEADLESS-1 mode 1280x800@60Hz
    exec env LD_LIBRARY_PATH=/run/opengl-driver/lib ${sunshine}
    for_window [class="^(vodka|vodka-continued|warp-game|larp|suspect-classic)\.exe$"] fullscreen enable
  '';
  # The GTA launch/kill scripts live in ~ (not packaged yet). gta-launch.sh takes
  # DISPLAY/WAYLAND_DISPLAY from its environment. Reconnecting (Sunshine restart, dropped
  # session) relaunches the entry: the same launcher already running is resumed as is,
  # another one is stopped first.
  gtaStart =
    launcher:
    pkgs.writeShellScript "sunshine-gta-start-${launcher}" ''
      exec ${home}/gta-launch.sh ${launcher} stream
    '';
  # A script: Sunshine splits prep commands on spaces and ignores quotes, so `sh -c '…'` fails.
  gtaStop = pkgs.writeShellScript "sunshine-gta-stop" ''
    ${home}/vodka-kill.sh
    ${systemctl} start --no-block steam-remote.service
  '';
  # steam-remote's Steam would grab Moonlight's virtual pad: paused while GTA runs.
  gtaApp = name: launcher: {
    inherit name;
    prep-cmd = [
      {
        do = "${systemctl} stop steam-remote.service";
        undo = "${gtaStop}";
      }
    ];
    detached = [ "${gtaStart launcher}" ];
  };
in
{
  # Moonlight streaming host for when nobody is logged in: a headless sway (1280x800)
  # that runs Sunshine, started at boot like steam-remote. Unlike Steam Remote Play it
  # captures a screen, so it streams games Steam can't track (vodka/umu: pressure-vessel's
  # setsid hides their windows from the Steam stream). Steam games and game transfers stay
  # on steam-remote; both run while logged out, and both stop while Hyprland runs.
  # Pair once: Moonlight shows a PIN, enter it at https://beast:47990 (the web UI asks
  # for an admin login on first visit).
  services.sunshine = {
    enable = true; # config files, firewall, uinput, avahi; the user unit stays unused
    autoStart = false;
    openFirewall = true;
    settings = {
      sunshine_name = "BeAsT";
      capture = "wlr";
      encoder = "nvenc";
      output_name = "HEADLESS-1";
      # Capture on the card sway renders on (WLR_RENDER_DRM_DEVICE): Sunshine defaults to
      # renderD128, the iGPU, and then every dmabuf screencopy fails (black stream).
      adapter_name = "/dev/dri/by-path/pci-0000:01:00.0-render";
      # Sunshine's virtual mouse is seen by every compositor, the greeter on the real
      # monitor too: the Deck's trackpad moved that cursor and kept the display awake.
      mouse = "disabled";
      # Remote play from another home crosses the internet (~1-2% UDP loss at peak):
      # 20% FEC (default) let in-game frames drop to black; 50% rebuilds most of them.
      fec_percentage = 50;
    };
    applications.apps = [
      { name = "Desktop"; }
      (gtaApp "GTA VI (Vodka)" "vodka")
      (gtaApp "GTA VI (Warp)" "warp")
      (gtaApp "GTA VI (LarpCity)" "larpcity")
      (gtaApp "GTA VI (Suspect)" "suspect")
    ];
  };

  systemd.services.stream-session = {
    description = "Headless sway with Sunshine for Moonlight streaming";
    wantedBy = [ "multi-user.target" ];
    after = [
      "systemd-user-sessions.service"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    environment = {
      PATH = lib.mkForce "/run/wrappers/bin:/run/current-system/sw/bin";
      XDG_SESSION_TYPE = "wayland";
      XDG_SESSION_CLASS = "user";
      WLR_BACKENDS = "headless";
      WLR_LIBINPUT_NO_DEVICES = "1";
      # Render on the NVIDIA card: on the default (the AMD iGPU, renderD128) vodka panics at
      # D3D12 device creation (int3 in larp-image) on sway's Xwayland.
      WLR_RENDER_DRM_DEVICE = "/dev/dri/by-path/pci-0000:01:00.0-render";
    };
    serviceConfig = {
      User = username;
      # A logind session, so the user manager (pipewire, dbus) runs for its lifetime.
      PAMName = "login";
      Restart = "on-failure";
      RestartSec = 10;
      ExecStart = "${pkgs.sway}/bin/sway --unsupported-gpu -c ${swayConfig}";
      # PAMName puts sway and Sunshine in a session scope outside this unit's cgroup, so a
      # stop (each deploy that changes the config) leaves the old Sunshine holding the
      # streaming ports, and the new one exits at once: Moonlight then fails until it is killed.
      ExecStartPre = "-${killSunshine}";
      ExecStopPost = "-${killSunshine}";
    };
  };

  # Quits the streamed app (its undo runs) after 15 min without Moonlight input: a Deck left
  # on AC never sleeps, so the game would run all night.
  systemd.services.sunshine-idle-quit = {
    description = "Quit Sunshine's app after 15 min without Moonlight input";
    wantedBy = [ "stream-session.service" ];
    bindsTo = [ "stream-session.service" ];
    after = [ "stream-session.service" ];
    environment = {
      IDLE_SECONDS = "900";
      SUNSHINE_USER = username;
      SUNSHINE_PASSWORD_FILE = "${home}/.config/sunshine/admin-password";
    };
    serviceConfig = {
      User = username;
      Restart = "on-failure";
      RestartSec = 30;
      ExecStart = "${pkgs.python3}/bin/python3 -I ${./sunshine-idle-quit.py}";
    };
  };

  # Off while Hyprland runs, as steam-remote (steam-remote.nix).
  systemd.user.services.stream-session-yield = {
    description = "Keep the Moonlight stream session off while Hyprland runs";
    wantedBy = [ "hyprland-session.target" ];
    partOf = [ "hyprland-session.target" ];
    after = [ "hyprland-session.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${systemctl} stop stream-session.service";
      ExecStop = "${systemctl} start --no-block stream-session.service";
    };
  };

  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id === "org.freedesktop.systemd1.manage-units" &&
          action.lookup("unit") === "stream-session.service" &&
          subject.user === "${username}") {
        return polkit.Result.YES;
      }
    });
  '';
}
