# Shared clipboard with the other machines (shared/kdeconnect-home.nix).
# SteamOS runs KDE Connect in Desktop Mode only; kdeconnect-gamemode runs it in Game Mode too.
# There gamescope owns the X clipboard (:0) and drops anything set from outside, so the daemon
# gets a private Xvfb display instead. steam-screenshot-clipboard puts each new Steam
# screenshot (Steam + R1) on that clipboard; KDE Connect sends it to the peers as an image.
# It also sends the file to the Mac by Taildrop, which works off the home LAN too:
# hosts/nbookpro/taildrop-receive.nix puts it on the Mac's clipboard.
{ lib, pkgs, ... }:
let
  mac = (import ../../shared/nbookpro-tailnet.nix).hostname;
  # Installed by bootstrap.sh, outside the PATH. Operator is `deck`, so no root needed.
  tailscale = "/opt/tailscale/tailscale";
  display = ":42";
  xclip = "${pkgs.xclip}/bin/xclip";
  # Steam saves to userdata/<account>/760/remote/<appid>/screenshots/<date>.jpg (thumbnails/
  # below it). A game's first screenshot creates the folder, so a new folder is scanned too.
  watcher = pkgs.writeShellApplication {
    name = "steam-screenshot-clipboard";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.inotify-tools
    ];
    text = ''
      root=$HOME/.local/share/Steam/userdata
      sent=
      copy() {
        case $1 in
          */760/remote/*/screenshots/*/*) return ;;
          */760/remote/*/screenshots/*.jpg) type=image/jpeg ;;
          */760/remote/*/screenshots/*.png) type=image/png ;;
          *) return ;;
        esac
        # xclip forks and serves the selection until the next copy takes it.
        DISPLAY=${display} ${xclip} -selection clipboard -t "$type" -i "$1" && echo "copied $1"
        # Once per file: Steam can close a screenshot more than once.
        [ "$1" = "$sent" ] && return
        sent=$1
        # In the background, so a Mac asleep or offline doesn't hold up the next screenshot.
        (timeout 120 ${tailscale} file cp "$1" ${mac}: && echo "sent $1 to ${mac}") &
      }
      inotifywait -m -r -q -e close_write -e moved_to -e create --format '%e %w%f' "$root" |
        while read -r event path; do
          case $event in
            *ISDIR*) while read -r f; do copy "$f"; done < <(find "$path" -type f) ;;
            CREATE) ;;
            *) copy "$path" ;;
          esac
        done
    '';
  };
  inGameMode = {
    PartOf = [ "gamescope-session.target" ];
    After = [ "gamescope-session.target" ];
  };
in
{
  imports = [ ../../shared/kdeconnect-home.nix ];

  nic.kdeconnect = {
    enable = true;
    host = "steamdeck";
    daemon = false; # SteamOS starts its own in Desktop Mode
  };

  systemd.user.services = {
    kdeconnect-xvfb = {
      Unit = inGameMode // {
        Description = "Private X display for KDE Connect's clipboard in Game Mode";
      };
      Service = {
        ExecStart = "${pkgs.xvfb}/bin/Xvfb ${display} -nolisten tcp -screen 0 64x64x24";
        Restart = "on-failure";
      };
    };

    kdeconnect-gamemode = {
      Unit = {
        Description = "KDE Connect in Game Mode";
        PartOf = [ "gamescope-session.target" ];
        Requires = [ "kdeconnect-xvfb.service" ];
        After = [
          "gamescope-session.target"
          "kdeconnect-xvfb.service"
        ];
      };
      Service = {
        ExecStartPre = [
          # Xvfb has no readiness signal: wait for its socket.
          (toString (
            pkgs.writeShellScript "wait-xvfb" ''
              for _ in $(seq 50); do
                [ -S /tmp/.X11-unix/X${lib.removePrefix ":" display} ] && exit 0
                sleep 0.2
              done
              exit 1
            ''
          ))
          # Bluetooth link provider off: peers are on the tailnet (customDevices), and its endless
          # BLE discovery shares the radio with Wi-Fi. Toggling it over D-Bus segfaults 26.04.
          (toString (
            pkgs.writeShellScript "kdeconnect-no-bluetooth" ''
              c=$HOME/.config/kdeconnect/config
              [ -f "$c" ] || exit 0
              ${pkgs.gnused}/bin/sed -i '/^disabled_providers=/d; s/^\[General\]$/[General]\ndisabled_providers=AsyncLinkProvider/' "$c"
            ''
          ))
        ];
        ExecStart = "/usr/bin/kdeconnectd";
        Environment = [
          "DISPLAY=${display}"
          "QT_QPA_PLATFORM=xcb"
        ];
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "gamescope-session.target" ];
    };

    steam-screenshot-clipboard = {
      Unit = inGameMode // {
        Description = "Steam screenshots to the KDE Connect clipboard";
        Requires = [ "kdeconnect-xvfb.service" ];
        After = [
          "gamescope-session.target"
          "kdeconnect-xvfb.service"
        ];
      };
      Service = {
        ExecStart = lib.getExe watcher;
        Restart = "on-failure";
        RestartSec = 10;
      };
      Install.WantedBy = [ "gamescope-session.target" ];
    };
  };
}
