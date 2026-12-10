# Runs right after nix-darwin's Dock writes and restart (userDefaults), as the user in
# their GUI session, so `defaults` reaches the Dock's own preferences.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = config.system.primaryUser;
  fix = pkgs.writeShellApplication {
    name = "dock-nextcloud-tile";
    text = builtins.readFile ./scripts/dock-nextcloud-tile.sh;
  };
in
{
  # -H: macOS sudo keeps root's HOME, so the script found no folder and did nothing (10/12).
  system.activationScripts.userDefaults.text = lib.mkAfter ''
    launchctl asuser "$(id -u -- ${user})" sudo -H --user=${user} -- ${lib.getExe fix} || true
  '';
}
