# The Mac never idle-sleeps, except on battery under 20% or without internet.
# The display still turns off, and closing the lid still sleeps: caffeinate -i
# doesn't cover the lid. Vorssaint's keep-awake has no internet condition and
# doesn't resume after its battery cutoff.
# `pmset -g | grep SleepDisabled` at 1 (`pmset disablesleep 1`) overrides all this.
# Check: `pmset -g assertions | grep caffeinate`, ~/Library/Logs/keep-awake.log.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  keep-awake = pkgs.writeShellApplication {
    name = "keep-awake";
    text = builtins.readFile ./scripts/keep-awake.sh;
  };
  logs = "${config.home.homeDirectory}/Library/Logs/keep-awake.log";
in
{
  launchd.agents.keep-awake = {
    enable = true;
    config = {
      ProgramArguments = [ (lib.getExe keep-awake) ];
      EnvironmentVariables.PATH = "/usr/bin:/bin:/usr/sbin:/sbin";
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Background";
      StandardOutPath = logs;
      StandardErrorPath = logs;
    };
  };
}
