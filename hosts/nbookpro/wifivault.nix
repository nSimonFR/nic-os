# Saved Wi-Fi networks <-> the Vaultwarden "Wi-Fi" org, every 30 min (pkgs/cli/wifivault).
# A LaunchAgent runs in the login session, so macOS can show its keychain approval for a
# newly saved network: answer "Always Allow" once per network. `wifivault` on PATH is the
# same wrapper, for one-off runs (`wifivault mac-export` from Terminal for a first bulk export).
{
  config,
  lib,
  pkgs,
  tailnetFqdn,
  ...
}:
let
  identity = builtins.head config.age.identityPaths;
  logs = "${config.home.homeDirectory}/Library/Logs/wifivault.log";
  wrapper = pkgs.writeShellApplication {
    name = "wifivault";
    runtimeInputs = [ pkgs.age ];
    text = ''
      umask 077
      pw=$(mktemp)
      trap 'rm -f "$pw"' EXIT
      age -d -i "${identity}" ${../../shared/wifivault-password.age} >"$pw"
      export WIFIVAULT_SERVER=https://${tailnetFqdn}/vaultwarden WIFIVAULT_EMAIL=nsimon+wifi@pm.me
      export WIFIVAULT_PASSWORD_FILE=$pw
      ${lib.getExe pkgs.wifivault} "$@"
    '';
  };
in
{
  home.packages = [ wrapper ];

  launchd.agents.wifivault = {
    enable = true;
    config = {
      ProgramArguments = [
        (lib.getExe wrapper)
        "sync"
      ];
      RunAtLoad = true;
      StartInterval = 1800;
      StandardOutPath = logs;
      StandardErrorPath = logs;
    };
  };
}
