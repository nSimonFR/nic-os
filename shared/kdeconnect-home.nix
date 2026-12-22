# KDE Connect for a Home Manager user: the clipboard follows you between the Mac, beast and
# the Deck. Copy on one, paste on another. The iPhone runs the KDE Connect app too: it gets
# what you copy while the app is open, and sends with its "send clipboard" button (iOS lets
# no app read the clipboard in the background). Apple's Universal Clipboard also links it to
# the Mac.
# The hosts sit on different LANs, so they find each other by tailnet IP ("devices by IP"),
# not by broadcast. Pairing is a one-time click per pair (Pair, then Accept on the other).
# Mac: KDE's release app (pkgs/desktop/kdeconnect-mac.nix), started at login by a LaunchAgent.
# beast: the daemon as a user service in the Hyprland session.
# Deck: SteamOS ships KDE Connect and starts it in Desktop Mode only; Game Mode has none.
# A received image lands on the clipboard as a file:// URL (text), which Electron apps paste as a
# path: `imagePaste` puts the picture back.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nic.kdeconnect;
  inherit (pkgs.stdenv.hostPlatform) isDarwin;
  # Tailnet IPs (pinned in the Tailscale admin console).
  hosts = {
    nbookpro = (import ./nbookpro-tailnet.nix).ip;
    beast = "100.125.240.34";
    steamdeck = "100.75.79.48";
    nphone = "100.112.22.60"; # the iPhone: a peer only, it runs no Home Manager
  };
  peers = lib.attrValues (lib.filterAttrs (n: _: n != cfg.host) hosts);
  app = "${pkgs.kdeconnect-mac}/Applications/KDE Connect.app";
  # The app forks kdeconnectd and its own D-Bus out of launchd's reach: a leftover daemon from
  # a previous run keeps port 1716 (the one tailmux forwards), so clear them first.
  # tailmux drops inbound UDP, so a peer that restarts can't find the Mac by itself: the Mac
  # says hello again every 2 min.
  # A peer reached through tailmux shows up as 127.0.0.1, and a file (an image on the
  # clipboard) fails: the Mac dials the peer back for it. When a peer hears both hellos, the
  # tailnet one wins (seen with the Deck, 2026-12-21). So the Mac first says hello on the LAN
  # only (customDevices empty), then by tailnet IP to the peers that did not link over the LAN.
  peerPairs = lib.concatStringsSep " " (
    lib.mapAttrsToList (n: ip: "${n}=${ip}") (lib.filterAttrs (n: _: n != cfg.host) hosts)
  );
  launcher = pkgs.writeShellScript "kdeconnect-launch" ''
    bin="${app}/Contents/MacOS"
    cli() { DBUS_SESSION_BUS_ADDRESS=unix:path=$bus "$bin/kdeconnect-cli" "$@" 2>/dev/null; }
    set_peers() {
      DBUS_SESSION_BUS_ADDRESS=unix:path=$bus ${lib.getBin pkgs.glib}/bin/gdbus call --session \
        --dest org.kde.kdeconnect --object-path /modules/kdeconnect \
        --method org.freedesktop.DBus.Properties.Set org.kde.kdeconnect.daemon customDevices \
        "<@as [$1]>" >/dev/null 2>&1
    }
    hello() {
      set_peers ""
      cli --refresh >/dev/null
      sleep 5
      # "- steamdeck: <id> on 192.168.1.25 via LAN (paired and reachable)"; names match the
      # host names here once lowercased (BeAsT, nPhone).
      # A link survives a peer that left (sleep, other network) until TCP gives up: probe it.
      lan=" "
      while read -r name addr; do
        /usr/bin/nc -z -G 2 "$addr" 1716 2>/dev/null && lan="$lan$name "
      done < <(cli -a | sed -nE 's/^- ([^:]+): [^ ]+ on ([0-9.]+) via.*/\1 \2/p' |
        awk '$2 !~ /^(127|100)\./ { print tolower($1), $2 }')
      far=""
      for p in ${peerPairs}; do
        case $lan in *" ''${p%%=*} "*) ;; *) far="$far''${far:+, }\"''${p#*=}\"" ;; esac
      done
      set_peers "$far"
      [ -z "$far" ] || cli --refresh >/dev/null
    }
    /usr/bin/pkill -x kdeconnectd || true
    /usr/bin/pkill -f "KDE Connect.app/Contents/MacOS/dbus-daemon" || true
    "$bin/KDE Connect" &
    app_pid=$!
    trap 'kill $app_pid 2>/dev/null; /usr/bin/pkill -x kdeconnectd' TERM INT
    while kill -0 $app_pid 2>/dev/null; do
      sleep 120 &
      wait $!
      bus_pid=$(/usr/bin/pgrep -P $app_pid dbus-daemon | head -1)
      [ -n "$bus_pid" ] || continue
      bus=$(/usr/sbin/lsof -a -p "$bus_pid" -U -Fn 2>/dev/null | sed -n 's|^n\(/tmp/dbus-[^ ]*\)$|\1|p' | head -1)
      [ -n "$bus" ] && hello
    done
    wait $app_pid
  '';
  configFile =
    if isDarwin then
      "${config.home.homeDirectory}/Library/Preferences/kdeconnect/config"
    else
      "${config.xdg.configHome}/kdeconnect/config";
  # QSettings writes a string list as a comma-separated value.
  line = "customDevices=${lib.concatStringsSep ", " peers}";
in
{
  options.nic.kdeconnect = {
    enable = lib.mkEnableOption "KDE Connect clipboard sync over the tailnet";
    host = lib.mkOption {
      type = lib.types.enum (lib.attrNames hosts);
      description = "This machine, left out of its own peer list.";
    };
    imagePaste = lib.mkEnableOption "pasting received images as images (Wayland)";
    daemon = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run the daemon. Off where the OS already starts it (SteamOS).";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # The daemon reads the file at start; a running Linux daemon takes the list over D-Bus.
        home.activation.kdeconnectPeers = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          f="${configFile}"
          mkdir -p "$(dirname "$f")"
          touch "$f"
          if ${pkgs.gnugrep}/bin/grep -q '^customDevices=' "$f"; then
            ${pkgs.gnused}/bin/sed -i 's|^customDevices=.*|${line}|' "$f"
          elif ${pkgs.gnugrep}/bin/grep -q '^\[General\]' "$f"; then
            ${pkgs.gnused}/bin/sed -i '/^\[General\]/a ${line}' "$f"
          else
            printf '[General]\n%s\n' '${line}' >>"$f"
          fi
          ${lib.optionalString (!isDarwin) ''
            DBUS_SESSION_BUS_ADDRESS=''${DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(id -u)/bus} \
              ${pkgs.systemd}/bin/busctl --user set-property org.kde.kdeconnect /modules/kdeconnect \
              org.kde.kdeconnect.daemon customDevices as ${toString (lib.length peers)} \
              ${lib.escapeShellArgs peers} 2>/dev/null || true
          ''}
        '';
      }
      (lib.mkIf (isDarwin && cfg.daemon) {
        home.packages = [ pkgs.kdeconnect-mac ];
        # Relaunched if it crashes.
        launchd.agents.kdeconnect = {
          enable = true;
          config = {
            ProgramArguments = [ "${launcher}" ];
            RunAtLoad = true;
            KeepAlive.SuccessfulExit = false;
            ProcessType = "Interactive";
          };
        };
      })
      (lib.mkIf (!isDarwin && cfg.daemon) {
        services.kdeconnect.enable = true;
      })
      (lib.mkIf (!isDarwin && cfg.imagePaste) {
        # `wl-paste --watch` feeds the clipboard's text/uri-list to the script on stdin.
        systemd.user.services.kdeconnect-image-paste = {
          Unit.PartOf = [ "graphical-session.target" ];
          Install.WantedBy = [ "graphical-session.target" ];
          Service = {
            Environment = [ "WAYLAND_DISPLAY=wayland-1" ];
            Restart = "on-failure";
            ExecStart = "${pkgs.wl-clipboard}/bin/wl-paste --type text/uri-list --watch ${pkgs.writeShellScript "kdeconnect-image-paste" ''
              read -r uri
              uri=''${uri%$'\r'}
              case $uri in
                file:///tmp/kdeconnect.daemon-*.PNG) ${pkgs.wl-clipboard}/bin/wl-copy --type image/png <"''${uri#file://}" ;;
              esac
            ''}";
          };
        };
      })
    ]
  );
}
