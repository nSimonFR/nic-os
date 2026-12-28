# The settle retro (shared/t3-settle-retro.nix) for the threads this Mac ran. A
# launchd agent, not a daemon: `claude` reads its login from the user's Keychain.
# On-demand: launchctl kickstart gui/$(id -u)/org.nix-community.home.t3-settle-retro
{
  config,
  lib,
  pkgs,
  ...
}:
let
  log = "${config.home.homeDirectory}/Library/Logs/t3-settle-retro.log";
in
{
  launchd.agents.t3-settle-retro = {
    enable = true;
    config = {
      ProgramArguments = [ (lib.getExe pkgs.t3-settle-retro) ];
      EnvironmentVariables = {
        # claude and its per-account commands (home/claude.nix).
        PATH = "${config.home.profileDirectory}/bin:/usr/bin:/bin";
        RETRO_DRY_RUN = "0";
      };
      StartInterval = 900;
      ProcessType = "Background";
      Nice = 10;
      StandardOutPath = log;
      StandardErrorPath = log;
    };
  };
}
