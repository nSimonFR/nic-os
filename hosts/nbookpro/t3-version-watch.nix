{
  pkgs,
  lib,
  config,
  ...
}:
let
  # Stale-server warning: see scripts/t3-version-watch.sh.
  agentNotify = (import ../../shared/notify.nix { inherit pkgs; }).agent {
    name = "t3-version-watch";
  };
  watch = pkgs.writeShellApplication {
    name = "t3-version-watch";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
    ];
    text = ''
      export AGENT_NOTIFY=${agentNotify}
      ${builtins.readFile ./scripts/t3-version-watch.sh}
    '';
  };
  logFile = "${config.xdg.stateHome}/t3-version-watch.log";
in
{
  launchd.agents.t3-version-watch = {
    enable = true;
    config = {
      ProgramArguments = [ (lib.getExe watch) ];
      RunAtLoad = true;
      StartInterval = 900;
      StandardOutPath = logFile;
      StandardErrorPath = logFile;
      LowPriorityIO = true;
      Nice = 10;
    };
  };
}
