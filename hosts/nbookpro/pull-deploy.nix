# Fallback for deploy-nbookpro.yml, whose hosted macOS runner cancelled five deploys
# in a day (09/12): a main commit the Mac still doesn't run after `grace` seconds is
# built and activated here. Pause: `sudo touch /var/lib/pull-deploy/paused`.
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
