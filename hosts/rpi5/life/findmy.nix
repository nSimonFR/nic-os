# hosts/rpi5/life/findmy.nix: Find My tags (pkgs/cli/findmy) from the iPhone, and the
# Pi's own broadcaster.
#
# Tailnet : Tailscale Serve :6176 → 127.0.0.1:3176 (socket-activate proxy)
#           → `findmy map` on 127.0.0.1:3177, asleep after 1 h.
#           The iPhone opens https://<tailnet>:6176/ in Safari (Add to Home Screen)
#           and imports the *_devices.json once: the private keys stay in that
#           browser; the Pi only relays Apple's encrypted reports.
# Storage : ~nsimon/.config/findmy on the SSD (Apple session + the macOS 26.7.1
#           `adid`, 4 MB). One-time setup as nsimon: copy the adid there, then
#           `findmy login` (Apple ID + 2FA code). The unit waits for both.
#           iPhones/Macs/AirPods live (optional): `findmy icloud-login` (2FA once,
#           session in icloud/), then `findmy icloud-link` and import its file in
#           the map. The server seals their iCloud fix for each virtual tag's
#           public key, asking for a fresh fix at most once a minute.
# Push    : `findmy push` every 10 min sends the latest fixes to the OwnTracks URLs in
#           ~/.config/findmy/owntracks.json (0600; HA's OwnTracks webhook → a
#           device_tracker.<device>_findmy per device on HA's map). Skipped without that file.
# Auth    : none of its own; the tailnet is the boundary (like FreeReps).
{
  config,
  pkgs,
  username,
  ...
}:
let
  home = config.users.users.${username}.home;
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

  systemd.services.findmy-map = {
    description = "Find My map (macless-haystack app + endpoint)";
    unitConfig.ConditionPathExists = [
      "${home}/.config/findmy/account.json"
      "${home}/.config/findmy/adid-26.7.1.x86_64"
    ];
    serviceConfig = {
      ExecStart = "${pkgs.findmy}/bin/findmy map --bind 127.0.0.1 --port ${toString backendPort} --no-open";
      User = username;
      Environment = [ "HOME=${home}" ];
      NoNewPrivileges = true;
      PrivateTmp = true;
    };
  };

  systemd.services.findmy-push = {
    description = "Find My: latest fixes to OwnTracks endpoints (Home Assistant)";
    unitConfig.ConditionPathExists = [
      "${home}/.config/findmy/owntracks.json"
      "${home}/.config/findmy/account.json"
    ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.findmy}/bin/findmy push";
      User = username;
      Environment = [ "HOME=${home}" ];
      NoNewPrivileges = true;
      PrivateTmp = true;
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
