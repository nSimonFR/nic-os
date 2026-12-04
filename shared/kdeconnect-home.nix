# KDE Connect for a Home Manager user: the clipboard follows you between the Mac, beast and
# the Deck. Copy on one, paste on another; the Mac hands it on to the iPhone through Apple's
# Universal Clipboard.
# The hosts sit on different LANs, so they find each other by tailnet IP ("devices by IP"),
# not by broadcast. Pairing is a one-time click per pair (Pair, then Accept on the other).
# Mac: KDE's release app (pkgs/desktop/kdeconnect-mac.nix), started at login by a LaunchAgent.
# beast: the daemon as a user service in the Hyprland session.
# Deck: SteamOS ships KDE Connect and starts it in Desktop Mode only; Game Mode has none.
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
  };
  peers = lib.attrValues (lib.filterAttrs (n: _: n != cfg.host) hosts);
  app = "${pkgs.kdeconnect-mac}/Applications/KDE Connect.app";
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
        # The app starts its own D-Bus and kdeconnectd; relaunched if it crashes.
        launchd.agents.kdeconnect = {
          enable = true;
          config = {
            ProgramArguments = [ "${app}/Contents/MacOS/KDE Connect" ];
            RunAtLoad = true;
            KeepAlive.SuccessfulExit = false;
            ProcessType = "Interactive";
          };
        };
      })
      (lib.mkIf (!isDarwin && cfg.daemon) {
        services.kdeconnect.enable = true;
      })
    ]
  );
}
