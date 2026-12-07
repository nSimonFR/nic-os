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
# An image copied on another machine arrives as a file: the receiving clipboard holds only its
# file:// URL (text), which Electron apps paste as a path. `imagePaste` turns it back into an image.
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
    nbookpro = "100.78.185.89";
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
  launcher = pkgs.writeShellScript "kdeconnect-launch" ''
    bin="${app}/Contents/MacOS"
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
      [ -n "$bus" ] && DBUS_SESSION_BUS_ADDRESS=unix:path=$bus "$bin/kdeconnect-cli" --refresh >/dev/null 2>&1
    done
    wait $app_pid
  '';
  # `wl-paste --watch` hands the clipboard's text/uri-list on stdin. The received file lives in a
  # temp dir the daemon may delete, so it is copied out before becoming image data.
  imagePaste = pkgs.writeShellApplication {
    name = "kdeconnect-image-paste";
    runtimeInputs = with pkgs; [
      wl-clipboard
      file
      coreutils
      gnused
    ];
    text = ''
      read -r uri || exit 0
      case $uri in file:///tmp/kdeconnect.daemon-*) ;; *) exit 0 ;; esac
      src=$(printf '%b' "$(printf '%s' "''${uri#file://}" | sed 's/%/\\x/g')")
      mime=$(file -b --mime-type "$src")
      case $mime in image/*) ;; *) exit 0 ;; esac
      dir="''${XDG_CACHE_HOME:-$HOME/.cache}/kdeconnect-images"
      mkdir -p "$dir"
      dest="$dir/$(date +%s%N).''${src##*.}"
      cp -- "$src" "$dest"
      wl-copy --type "$mime" <"$dest"
      find "$dir" -type f -printf '%T@ %p\n' | sort -rn | tail -n +21 | cut -d' ' -f2- | xargs -r rm --
    '';
  };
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
    imagePaste = lib.mkEnableOption "pasting images received from another machine as images (Wayland)";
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
        systemd.user.services.kdeconnect-image-paste = {
          Unit = {
            Description = "Paste images received over KDE Connect as images";
            After = [ "graphical-session.target" ];
            PartOf = [ "graphical-session.target" ];
          };
          Service = {
            Environment = [ "WAYLAND_DISPLAY=wayland-1" ];
            ExecStart = "${lib.getExe' pkgs.wl-clipboard "wl-paste"} --type text/uri-list --watch ${lib.getExe imagePaste}";
            Restart = "on-failure";
            RestartSec = 5;
          };
          Install.WantedBy = [ "graphical-session.target" ];
        };
      })
    ]
  );
}
