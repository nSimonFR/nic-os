# Arkose+ climbing sessions → /var/lib/arkose-sync/sessions.json.
#
# No password: tailnet-mitm captures the app's resume token when the phone opens Arkose+ on
# the tailnet, which starts this unit; an hourly timer catches later tops. If the token is
# logged out the unit fails and alerts: open the app on the tailnet again.
#
# Arkose+ shares its ingress (57.130.73.159) with other apps, which therefore also route via
# rpi5, undecrypted, and fail while it is down. IPv4 only: an AAAA would bypass the capture.
{ pkgs, ... }:
let
  dir = "/var/lib/arkose-sync";
  # tailnet-mitm's user; its addon writes token.json here.
  mitmGroup = "sumeria-mitm";
in
{
  services.tailnet-mitm.targets.arkose = {
    hosts = [
      "plus.arkose.com"
      "www.sboulder.com"
    ];
    allowHosts = "^(plus\\.arkose\\.com|(www\\.)?sboulder\\.com):";
    addon = "${../scripts/lib/nicos_scripts/mitm/arkose.py}";
    nativeArgs = [
      "--arkose-token"
      "${dir}/token.json"
    ];
  };

  users.users.arkose-sync = {
    isSystemUser = true;
    group = "arkose-sync";
  };
  users.groups.arkose-sync = { };

  systemd.tmpfiles.rules = [ "d ${dir} 0770 arkose-sync ${mitmGroup} - -" ];

  systemd.services.arkose-sync = {
    description = "Sync Arkose+ climbing sessions";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    environment.ARKOSE_DIR = dir;
    serviceConfig = {
      Type = "oneshot";
      User = "arkose-sync";
      Group = "arkose-sync";
      ExecStart = "${pkgs.nicos-scripts}/bin/arkose-sync";
      TimeoutStartSec = "5min";
      ProtectSystem = "strict";
      ReadWritePaths = [ dir ];
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };

  systemd.paths.arkose-sync = {
    description = "Run arkose-sync when the app's token is captured";
    wantedBy = [ "paths.target" ];
    pathConfig.PathChanged = "${dir}/token.json";
  };

  systemd.timers.arkose-sync = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "5m";
    };
  };
}
