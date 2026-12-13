# Desktop popup when the auto-upgrade switches beast (system + Home Manager):
# which PRs landed, or that it failed. Skipped while nsimon is logged out; the
# next upgrade run then shows everything since the last popup.
{ config, pkgs, ... }:
let
  notify = pkgs.writeShellApplication {
    name = "beast-upgrade-notify";
    runtimeInputs = with pkgs; [
      config.nix.package
      coreutils
      curl
      gawk
      jq
      libnotify
      util-linux
    ];
    text = builtins.readFile ./upgrade-notify.sh;
  };
in
{
  # "-": a popup problem never marks the upgrade itself failed.
  systemd.services.nixos-upgrade = {
    serviceConfig.ExecStartPost = [ "-${notify}/bin/beast-upgrade-notify" ];
    onFailure = [ "beast-upgrade-failed.service" ];
  };
  systemd.services.beast-upgrade-failed = {
    description = "Popup: nixos-upgrade failed";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${notify}/bin/beast-upgrade-notify failed";
    };
  };
}
