# hosts/rpi5/life/findmy.nix: Find My tags (pkgs/cli/findmy) from the iPhone, and the
# Pi's own broadcaster.
#
# Tailnet : Tailscale Serve :6176 → 127.0.0.1:3176 (socket-activate proxy)
#           → `findmy map` on 127.0.0.1:3177, asleep after 1 h.
#           The iPhone opens https://<tailnet>:6176/ in Safari (Add to Home Screen)
#           and imports the *_devices.json once: the private keys stay in that
#           browser; the Pi only relays Apple's encrypted reports.
# Storage : /var/lib/findmy/.config/findmy on the SSD, owned by the `findmy` system user
#           (0700): Apple session and password, iCloud session, accessory/tag keys,
#           the macOS 26.7.1 `adid`. Agents run as nsimon and can't read it; the CLI
#           runs as that user: `sudo -u findmy HOME=/var/lib/findmy findmy <cmd>`.
#           One-time setup: put the adid there, then `findmy login` (Apple ID + 2FA).
#           The unit waits for both.
#           iPhones/Macs/AirPods live (optional): `findmy icloud-login` (2FA once,
#           session in icloud/), then `findmy icloud-link` and import its file in
#           the map. The server seals their iCloud fix for each virtual tag's
#           public key, asking for a fresh fix at most once a minute.
# Push    : `findmy push` every 10 min sends the latest fixes to the OwnTracks URLs in
#           ~/.config/findmy/owntracks.json (0600; HA's OwnTracks webhook → a
#           device_tracker.<device>_findmy per device on HA's map). Skipped without that file.
# Auth    : none of its own; the tailnet is the boundary (like FreeReps).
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
  externalPort = 6176;
  proxyPort = 3176;
  backendPort = 3177;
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

  systemd.services.findmy-map = {
    description = "Find My map (macless-haystack app + endpoint)";
    unitConfig.ConditionPathExists = [
      "${home}/.config/findmy/account.json"
      "${home}/.config/findmy/adid-26.7.1.x86_64"
    ];
    serviceConfig = hardening // {
      ExecStart = "${pkgs.findmy}/bin/findmy map --bind 127.0.0.1 --port ${toString backendPort} --no-open";
    };
  };

  systemd.services.findmy-push = {
    description = "Find My: latest fixes to OwnTracks endpoints (Home Assistant)";
    unitConfig.ConditionPathExists = [
      "${home}/.config/findmy/owntracks.json"
      "${home}/.config/findmy/account.json"
    ];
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

  services.socketActivate.findmy-map = {
    enable = true;
    realUnit = "findmy-map.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString backendPort}";
    # A cold start re-imports FindMy.py (8-90 s on the Pi's busy disk): stay warm an hour.
    idleSec = 3600;
    readyProbe = {
      url = "http://127.0.0.1:${toString backendPort}/macless-haystack/";
      timeoutSec = 30;
    };
  };

  nic.services.findmy.backup = [ "none" ];
  nic.services.findmy.backupNote = "Apple session and Apple's adid only; re-created with `findmy login`, and the adid is kept on beast.";
  nic.services.findmy.public = {
    order = 41; # untiled: the iPhone opens it from its home screen
    port = externalPort;
    backend = "http://127.0.0.1:${toString proxyPort}";
  };
}
