# Find My (OpenHaystack) broadcaster for NixOS hosts: nearby Apple devices relay this
# host's location, fetched with `findmy` (pkgs/cli/findmy). The Steam Deck runs the
# same script from hosts/steamdeck/bootstrap.sh.
#
# The advertisement key is not in this public repo: put the 28-byte key (base64,
# printed by `findmy new <host>`) in keyFile; the unit waits for it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nic.findmyAdvertise;
in
{
  options.nic.findmyAdvertise = {
    enable = lib.mkEnableOption "the Find My (OpenHaystack) broadcaster";
    hci = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = "Bluetooth controller index (hciN).";
    };
    keyOwner = lib.mkOption {
      type = lib.types.str;
      default = "root";
      description = "Owner of the key's directory; the key is broadcast in clear, so a user may own it.";
    };
    keyFile = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/findmy-advertise/adv-key";
      description = "Advertisement key, base64. Kept out of the store.";
    };
  };

  config = lib.mkIf cfg.enable {
    hardware.bluetooth.enable = lib.mkDefault true;

    systemd.tmpfiles.rules = [ "d /var/lib/findmy-advertise 0755 ${cfg.keyOwner} root -" ];

    # Starts the broadcaster as soon as the key is put in place, without a reboot.
    systemd.paths.findmy-advertise = {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathExists = cfg.keyFile;
    };

    systemd.services.findmy-advertise = {
      description = "Find My (OpenHaystack) advertisement";
      after = [ "bluetooth.service" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = cfg.keyFile;
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 -I ${./findmy-advertise.py} --key-file ${cfg.keyFile} --hci ${toString cfg.hci}";
        DynamicUser = true;
        # Raw HCI commands need only this; no root.
        AmbientCapabilities = [ "CAP_NET_RAW" ];
        CapabilityBoundingSet = [ "CAP_NET_RAW" ];
        NoNewPrivileges = true;
        RestrictAddressFamilies = [
          "AF_BLUETOOTH"
          "AF_UNIX"
        ];
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        Restart = "on-failure";
        RestartSec = 30;
      };
    };
  };
}
