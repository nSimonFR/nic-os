# Fallback for deploy-nbookpro.yml: hosted macOS runners are sometimes all taken,
# and five deploys in a day were cancelled after 15 min in the queue (09/12).
# Every 15 min this checks main; once a commit has been there `grace` seconds
# and the Mac still doesn't run its system, it builds and activates it locally,
# as the Cachix agent would. When CI keeps up it only evaluates, once per commit.
# Log: /var/log/pull-deploy.log. Pause: `sudo touch /var/lib/pull-deploy/paused`.
{
  config,
  lib,
  pkgs,
  hostname,
  ...
}:
let
  pullDeploy = pkgs.writeShellApplication {
    name = "pull-deploy";
    runtimeInputs = [
      config.nix.package
      pkgs.curl
      pkgs.coreutils
    ];
    text = builtins.readFile ./scripts/pull-deploy.sh;
  };
in
{
  environment.systemPackages = [ pullDeploy ];

  launchd.daemons.pull-deploy.serviceConfig = {
    ProgramArguments = [
      (lib.getExe pullDeploy)
      "nSimonFR/nic-os"
      hostname
      "1800" # grace: CI's usual time to deploy, with margin
    ];
    StartInterval = 900;
    RunAtLoad = false;
    StandardOutPath = "/var/log/pull-deploy.log";
    StandardErrorPath = "/var/log/pull-deploy.log";
  };
}
