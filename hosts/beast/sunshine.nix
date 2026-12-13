{
  config,
  pkgs,
  username,
  ...
}:
let
  hyprctl = "${config.programs.hyprland.package}/bin/hyprctl";
  home = "/home/${username}";
  # The vodka launch/kill scripts live in ~ (not packaged yet); MON/SINK are the launcher's
  # options for another output and the default (Sunshine's virtual) sink.
  gtaStart = pkgs.writeShellScript "sunshine-gta-start" ''
    ${home}/vodka-kill.sh
    MON=SUNSHINE RES=1280x800 SINK= exec ${home}/vodka-launch.sh
  '';
in
{
  # Moonlight streaming host (Steam Deck, phone) inside the Hyprland session. Unlike Steam
  # Remote Play it captures a screen, so it works for games Steam can't track (vodka/umu
  # games: pressure-vessel's setsid hides their windows from the Steam stream).
  # Each app makes a headless 1280x800 Hyprland output, SUNSHINE (monitor rule in
  # dotfiles/hypr/hyprland.lua), puts the game on it and removes it on quit, so the desk
  # monitors are left alone. Pair once: Moonlight shows a PIN, enter it at
  # https://beast:47990 (the web UI asks for an admin login on first visit).
  services.sunshine = {
    enable = true;
    autoStart = true; # user unit, wanted by graphical-session.target
    openFirewall = true;
    settings = {
      sunshine_name = "BeAsT";
      capture = "wlr";
      encoder = "nvenc";
      output_name = "SUNSHINE";
    };
    applications.apps = [
      {
        name = "Desktop (1280x800)";
        prep-cmd = [
          {
            do = "${hyprctl} output create headless SUNSHINE";
            undo = "${hyprctl} output remove SUNSHINE";
          }
        ];
      }
      {
        name = "GTA VI";
        prep-cmd = [
          {
            do = "${hyprctl} output create headless SUNSHINE";
            undo = "${pkgs.bash}/bin/sh -c '${home}/vodka-kill.sh; ${hyprctl} output remove SUNSHINE'";
          }
        ];
        detached = [ "${gtaStart}" ];
      }
    ];
  };
}
