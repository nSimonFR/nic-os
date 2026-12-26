{
  lib,
  pkgs,
  username,
  ...
}:
let
  home = "/home/${username}";
  # What the logged-out streaming sessions are doing, one line each, in a world-readable
  # file: the greeter (another user, no access to ~) shows it.
  # - Moonlight: Sunshine's last CLIENT (DIS)CONNECTED log line, and a running vodka game
  #   (it keeps running after the Deck leaves without quitting).
  # - Steam: one `reaper SteamLaunch AppId=N` per running game, named from its manifest.
  statusWriter = pkgs.writeShellScript "stream-status" ''
    PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.gnused
        pkgs.procps
        pkgs.systemd
      ]
    }
    out=/run/stream-status/status
    steam=${home}/.local/share/Steam
    while :; do
      msg=()
      if systemctl is-active -q stream-session.service; then
        last=$(grep -aoE 'CLIENT (DIS)?CONNECTED' ${home}/.config/sunshine/sunshine.log 2>/dev/null | tail -1)
        # The session only runs while nobody is logged in, so a vodka game is the streamed one.
        game=
        pgrep -u ${username} -f 'vodka(-continued)?[.]exe run' >/dev/null && game="GTA VI"
        if [[ $last == "CLIENT CONNECTED" ]]; then
          msg+=("Moonlight: streaming ''${game:-the desktop}")
        elif [[ -n $game ]]; then
          msg+=("Moonlight: $game is running, nobody connected")
        fi
      fi
      libs=$(sed -n 's/^[[:space:]]*"path"[[:space:]]*"\(.*\)"/\1/p' $steam/steamapps/libraryfolders.vdf 2>/dev/null)
      for id in $(pgrep -u ${username} -a -x reaper | grep -oE 'SteamLaunch AppId=[0-9]+' | grep -oE '[0-9]+$' | sort -u); do
        name=
        for l in $steam $libs; do
          f=$l/steamapps/appmanifest_$id.acf
          [[ -r $f ]] && name=$(sed -n 's/^[[:space:]]*"name"[[:space:]]*"\(.*\)"/\1/p' "$f") && break
        done
        msg+=("Steam: ''${name:-a non-Steam game} is running")
      done
      printf '%s\n' "''${msg[@]}" | grep . > $out.tmp
      mv -f $out.tmp $out
      sleep 10
    done
  '';
  # Runs in the greeter's Hyprland: mirrors the status as a Hyprland notification, kept
  # up while it lasts (re-sent hourly; notifications need a timeout).
  greeterNotify = pkgs.writeShellScript "greeter-stream-notify" ''
    PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.hyprland
      ]
    }
    prev= sent=0
    while :; do
      cur=$(cat /run/stream-status/status 2>/dev/null)
      now=$(date +%s)
      if [[ $cur != "$prev" ]] || { [[ -n $cur ]] && (( now - sent > 3600 )); }; then
        hyprctl dismissnotify >/dev/null
        if [[ -n $cur ]]; then
          hyprctl notify -1 7200000 'rgb(4fc3f7)' "fontsize:22 ''${cur//$'\n'/  ·  }" >/dev/null
        fi
        prev=$cur sent=$now
      fi
      sleep 5
    done
  '';
in
{
  systemd.services.stream-status = {
    description = "Write what the Moonlight and Steam streaming sessions are playing";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      User = username;
      RuntimeDirectory = "stream-status";
      RuntimeDirectoryMode = "0755";
      ExecStart = statusWriter;
      Restart = "always";
      RestartSec = 10;
    };
  };

  # Started by the greeter's Hyprland (configuration.nix).
  environment.etc."stream-status/greeter-notify".source = greeterNotify;
}
