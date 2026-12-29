# `journalctl --namespace=apps -u <unit>`: nsimon reads these units' logs without root.
# The main journal stays root-only: it carries secrets, so never list an auth, mail,
# messaging, finance, document or location unit here.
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
    "home-assistant"
    "immich-server"
    "psi-oom"
    "restic-backups-storj-daily"
    "romm"
    "ryot"
  ];
  # journald drops a line that matches, before storing it. No backslashes: systemd unescapes them.
  credentials = [
    "(bearer|basic) +[a-z0-9._~+/=-]{16,}"
    ''(token|secret|passw(or)?d|api[_-]?key|credential|authorization|cookie|session_?id|signature)[a-z0-9_-]*["']*[ ]*[:=][ ]*["']*[^] "'&,;})[]{8,}''
    ''[?&#](key|code|sig|authsig|auth|slug|t)=[^& "']{8,}''
    "://[^/ @]+@"
    "/webhook/[^/ ]{8,}"
    "bot[0-9]{6,}:[a-z0-9_-]{20,}"
    "eyJ[a-z0-9_-]{8,}[.][a-z0-9._-]+"
    "(?<![a-z0-9])(sk-|gh[a-z]_|github_pat_|xox[a-z]-|glpat-|tskey-|AIza|AKIA)[a-z0-9_-]{8,}"
    "(?<![0-9a-f])[0-9a-f]{48,}(?![0-9a-f])"
  ];
in
{
  systemd.services = lib.genAttrs units (_: {
    serviceConfig = {
      LogNamespace = namespace;
      LogFilterPatterns = map (p: "~(?i)${p}") credentials;
    };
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
