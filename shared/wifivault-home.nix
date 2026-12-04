# wifivault for a Home Manager user (pkgs/cli/wifivault): Wi-Fi networks <-> the Vaultwarden
# "Wi-Fi" org every 30 min. macOS: a LaunchAgent, in the login session so macOS can show the
# keychain approval for a newly saved network. Linux: a user timer on NetworkManager (a
# non-NixOS host needs a polkit rule, see hosts/steamdeck/bootstrap.sh; on NixOS the user
# needs the networkmanager group). `wifivault` on PATH is the same wrapper, for one-off runs.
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
      })
    ]
  );
}
