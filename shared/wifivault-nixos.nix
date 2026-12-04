# wifivault as a NixOS root service (pkgs/cli/wifivault): Wi-Fi networks <-> the Vaultwarden
# "Wi-Fi" org through NetworkManager or iwd (whichever the host enables): when a network is
# saved (a path unit on the profiles folder), and every 30 min for networks saved elsewhere.
# Root needs no polkit rule, and iwd keeps its networks in root-only /var/lib/iwd.
#   nic.wifivault = { enable = true; server = "https://<tailnetFqdn>/vaultwarden";
#                     passwordFile = config.age.secrets.wifivault-password.path; };
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nic.wifivault;
  nm = config.networking.networkmanager.enable;
  profiles = if nm then "/etc/NetworkManager/system-connections" else "/var/lib/iwd";
  run = pkgs.writeShellApplication {
    name = "wifivault-sync";
    runtimeInputs = lib.optional nm config.networking.networkmanager.package;
    text = ''
      export WIFIVAULT_SERVER=${cfg.server} WIFIVAULT_EMAIL=${cfg.email}
      export WIFIVAULT_PASSWORD_FILE=$CREDENTIALS_DIRECTORY/password
      export WIFIVAULT_BACKEND=${if nm then "nm" else "iwd"} XDG_STATE_HOME=$STATE_DIRECTORY
      exec ${lib.getExe cfg.package} sync
    '';
  };
in
{
  options.nic.wifivault = {
    enable = lib.mkEnableOption "Wi-Fi password sync with Vaultwarden";
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.wifivault;
      defaultText = lib.literalExpression "pkgs.wifivault";
    };
    server = lib.mkOption { type = lib.types.str; };
    email = lib.mkOption {
      type = lib.types.str;
      default = "nsimon+wifi@pm.me";
    };
    passwordFile = lib.mkOption {
      type = lib.types.str;
      description = "File holding the account's master password (an agenix secret).";
    };
    interval = lib.mkOption {
      type = lib.types.str;
      default = "30min";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = nm || config.networking.wireless.iwd.enable;
        message = "nic.wifivault needs networking.networkmanager or networking.wireless.iwd";
      }
    ];
    systemd.services.wifivault = {
      description = "Sync Wi-Fi networks with Vaultwarden";
      wants = [ "network-online.target" ];
      after = [
        "network-online.target"
      ]
      ++ lib.optional nm "NetworkManager.service"
      ++ lib.optional (!nm) "iwd.service";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe run;
        LoadCredential = "password:${cfg.passwordFile}";
        StateDirectory = "wifivault";
      };
    };
    systemd.timers.wifivault = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.interval;
      };
    };
    # Its own imports change the folder too; the sync that follows has nothing to do.
    systemd.paths.wifivault = {
      wantedBy = [ "paths.target" ];
      pathConfig.PathChanged = profiles;
    };
  };
}
