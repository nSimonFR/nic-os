# `journalctl --namespace=apps -u <unit>`: nsimon reads these units' logs without root.
# The main journal stays root-only: it carries secrets, so never list an auth, mail,
# messaging, finance, document or location unit here, nor home-assistant (integrations log
# URLs with tokens). Read a unit's real log before adding it. LogFilterPatterns is no
# safety net: tested on systemd 262, it let matching lines through.
#
# A namespace gives the unit private mounts: never list one that activates a system or
# starts root shells (cachix-agent, t3code), its mounts would not reach the host.
{ lib, username, ... }:
let
  namespace = "apps";
  dir = "/var/log/journal/%m.${namespace}";
  units = [
    "aperture-config-sync"
    "backup-freshness"
    "immich-server"
    "psi-oom"
    "restic-backups-storj-daily"
    "romm"
    "ryot"
  ];
in
{
  systemd.services = lib.genAttrs units (_: {
    serviceConfig.LogNamespace = namespace;
  });

  systemd.tmpfiles.rules = [
    "d ${dir} 2755 root systemd-journal - -"
    "A+ ${dir} - - - - u:${username}:r-x,d:u:${username}:r-x"
  ];
  # A namespace defaults to 10% of the disk.
  environment.etc."systemd/journald@${namespace}.conf".text = ''
    [Journal]
    SystemMaxUse=200M
  '';
}
