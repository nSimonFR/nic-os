# hosts/rpi5/life/findmy.nix: Find My devices (pkgs/cli/findmy) on Home Assistant's map,
# and the Pi's own broadcaster.
#
# Storage : /var/lib/findmy/.config/findmy on the SSD, owned by the `findmy` system user
#           (0700): Apple session and password, iCloud session, accessory/tag keys,
#           the macOS 26.7.1 `adid`. Agents run as nsimon and can't read it; the CLI
#           runs as that user: `sudo -u findmy HOME=/var/lib/findmy findmy <cmd>`.
#           One-time setup: put the adid there, then `findmy login` (Apple ID + 2FA).
#           iPhones/AirPods: `findmy icloud-login` (2FA once, session in icloud/).
# Push    : `findmy push` every 10 min sends the latest fixes to the OwnTracks URLs in
#           ~/.config/findmy/owntracks.json (0600; HA's OwnTracks webhook → a
#           device_tracker.<device>_findmy per device on HA's map). Skipped without that file.
{
  pkgs,
  username,
  ...
}:
let
  home = "/var/lib/findmy";
  # The keys stay off nsimon (every agent's user); only the network is needed.
  hardening = {
    User = "findmy";
    Group = "findmy";
    Environment = [ "HOME=${home}" ];
    StateDirectory = "findmy";
    StateDirectoryMode = "0700";
    UMask = "0077";
    NoNewPrivileges = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectControlGroups = true;
    RestrictSUIDSGID = true;
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
      "AF_UNIX"
    ];
  };
in
{
  imports = [ ../../../shared/findmy-advertise.nix ];

  # Relies on HA's `bluetooth` config entry being disabled (UI-only): its scan rewrites the
  # Pi's single random address every ~10 s, and the advertiser can't set its own.
  nic.findmyAdvertise = {
    enable = true;
    keyOwner = username;
  };

  environment.systemPackages = [ pkgs.findmy ];

  users.users.findmy = {
    isSystemUser = true;
    group = "findmy";
    inherit home;
  };
  users.groups.findmy = { };

  # One-shot move from nsimon's home (before 2026-12); no-op once moved.
  system.activationScripts.findmyMoveState = {
    deps = [ "users" ];
    text = ''
      old=/home/${username}/.config/findmy
      if [ -d "$old" ] && [ ! -e ${home}/.config/findmy ]; then
        install -d -m 0700 -o findmy -g findmy ${home} ${home}/.config
        mv "$old" ${home}/.config/findmy
        chown -R findmy:findmy ${home}
      fi
    '';
  };

  systemd.services.findmy-push = {
    description = "Find My: latest fixes to OwnTracks endpoints (Home Assistant)";
    unitConfig = {
      ConditionPathExists = [
        "${home}/.config/findmy/owntracks.json"
        "${home}/.config/findmy/account.json"
      ];
      # ~230 CPU s and 164 MiB per run: skipped while memory stalls (PSI full
      # above 10 % over the last minute), the next tick catches up.
      ConditionMemoryPressure = "10%/1min";
    };
    serviceConfig = hardening // {
      Type = "oneshot";
      ExecStart = "${pkgs.findmy}/bin/findmy push";
      TimeoutStartSec = "15min";
    };
  };
  systemd.timers.findmy-push = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitInactiveSec = "10min";
    };
  };

  nic.services.findmy.backup = [ "none" ];
  nic.services.findmy.backupNote = "Apple session, device keys and Apple's adid; kept off backups on purpose (re-created with `findmy login`, keys from the Mac, adid on beast).";
}
