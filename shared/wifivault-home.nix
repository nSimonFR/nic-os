# wifivault for a Home Manager user (pkgs/cli/wifivault): Wi-Fi networks <-> the Vaultwarden
# "Wi-Fi" org. It syncs as soon as the device saves a network, and every 30 min to fetch
# networks saved elsewhere. Saved networks join on their own (autojoin); the sync only
# spreads the passwords.
# macOS: a LaunchAgent, in the login session so macOS can show the keychain approval for a
# newly saved network; launchd also runs it when the known-networks list changes, so the
# approval appears just after you join a new network. Networks saved before the first sync
# are never asked about: `wifivault mac-export` (from Terminal) exports those.
# Linux: a user timer on NetworkManager, plus a watcher on NetworkManager's NewConnection
# signal (the profiles folder is root-only, so a path unit can't watch it). A non-NixOS host
# needs a polkit rule, see hosts/steamdeck/bootstrap.sh; on NixOS the user needs the
# networkmanager group. `wifivault` on PATH is the same wrapper, for one-off runs.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nic.wifivault;
  wrapper = pkgs.writeShellApplication {
    name = "wifivault";
    runtimeInputs = [ pkgs.age ];
    text = ''
      umask 077
      pw=$(mktemp)
      trap 'rm -f "$pw"' EXIT
      age -d -i "${cfg.identity}" ${./wifivault-password.age} >"$pw"
      export WIFIVAULT_SERVER=${cfg.server} WIFIVAULT_EMAIL=${cfg.email}
      export WIFIVAULT_PASSWORD_FILE=$pw
      # nmcli may be the distro's (SteamOS): /usr/bin is not on a user unit's PATH.
      PATH=$PATH:/usr/bin ${lib.getExe pkgs.wifivault} "$@"
    '';
  };
  # A new profile is saved before the network is up: give it time to get online.
  watcher = pkgs.writeShellApplication {
    name = "wifivault-watch";
    runtimeInputs = [ pkgs.glib ];
    text = ''
      gdbus monitor --system --dest org.freedesktop.NetworkManager \
        --object-path /org/freedesktop/NetworkManager/Settings |
        while read -r line; do
          case $line in
            *Settings.NewConnection*)
              sleep 30
              systemctl --user start --no-block wifivault.service
              ;;
          esac
        done
    '';
  };
in
{
  options.nic.wifivault = {
    enable = lib.mkEnableOption "Wi-Fi password sync with Vaultwarden";
    server = lib.mkOption {
      type = lib.types.str;
      description = "Vaultwarden URL, e.g. https://<tailnet host>/vaultwarden.";
    };
    email = lib.mkOption {
      type = lib.types.str;
      default = "nsimon+wifi@pm.me";
    };
    identity = lib.mkOption {
      type = lib.types.str;
      description = "age identity that decrypts shared/wifivault-password.age.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      { home.packages = [ wrapper ]; }
      (lib.mkIf pkgs.stdenv.isDarwin {
        launchd.agents.wifivault = {
          enable = true;
          config = {
            ProgramArguments = [
              (lib.getExe wrapper)
              "sync"
            ];
            RunAtLoad = true;
            StartInterval = 1800;
            # Root-only, but launchd watches it itself: it changes when a network is saved.
            WatchPaths = [ "/Library/Preferences/com.apple.wifi.known-networks.plist" ];
            ThrottleInterval = 60;
            StandardOutPath = "${config.home.homeDirectory}/Library/Logs/wifivault.log";
            StandardErrorPath = "${config.home.homeDirectory}/Library/Logs/wifivault.log";
          };
        };
      })
      (lib.mkIf pkgs.stdenv.isLinux {
        systemd.user.services.wifivault = {
          Unit.Description = "Sync Wi-Fi networks with Vaultwarden";
          Service = {
            Type = "oneshot";
            ExecStart = "${lib.getExe wrapper} sync";
          };
        };
        systemd.user.timers.wifivault = {
          Unit.Description = "Sync Wi-Fi networks with Vaultwarden every 30 min";
          Timer = {
            OnBootSec = "2min";
            OnUnitActiveSec = "30min";
          };
          Install.WantedBy = [ "timers.target" ];
        };
        systemd.user.services.wifivault-watch = {
          Unit.Description = "Sync Wi-Fi networks when NetworkManager saves one";
          Service = {
            ExecStart = lib.getExe watcher;
            # systemctl comes from the host (SteamOS), like nmcli.
            Environment = "PATH=/usr/bin:/run/current-system/sw/bin";
            Restart = "always";
            RestartSec = 30;
          };
          Install.WantedBy = [ "default.target" ];
        };
      })
    ]
  );
}
