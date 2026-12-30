# Pull-based deploy: the Deck applies each new commit of nic-os main itself.
# Nothing here builds outside cache.nixos.org, so no Cachix push or CI deploy job.
# It asks GitHub every 5 minutes while awake and on AC, and waits for a running game to end:
# a switch can restart Tender. A commit that lands during sleep is applied on wake.
{ config, pkgs, ... }:
let
  update = pkgs.writeShellApplication {
    name = "nic-os-update";
    runtimeInputs = with pkgs; [
      coreutils
      git
      home-manager
      procps
    ];
    text = ''
      applied=${config.xdg.stateHome}/nic-os-update.stamp
      main=$(git ls-remote https://github.com/nSimonFR/nic-os refs/heads/main | cut -f1) || main=
      if [ -z "$main" ] || [ "$main" = "$(cat "$applied" 2>/dev/null)" ]; then
        exit 0
      fi
      if pgrep -f "reaper SteamLaunch" >/dev/null; then
        echo "$main waits for the game to end"
        exit 0
      fi
      home-manager switch -b hm-backup --flake "github:nSimonFR/nic-os/$main#deck@steamdeck"
      echo "$main" >"$applied"
    '';
  };
in
{
  systemd.user.services.nic-os-update = {
    Unit = {
      Description = "Apply nic-os main (home-manager switch)";
      ConditionACPower = true;
      # The switch it runs must not restart it mid-run.
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "oneshot";
      Environment = [ "PATH=/nix/var/nix/profiles/default/bin:/usr/bin" ];
      ExecStart = "${update}/bin/nic-os-update";
    };
  };
  systemd.user.timers.nic-os-update = {
    Unit.Description = "Look for a new nic-os main every 5 minutes";
    Timer = {
      OnCalendar = "*:0/5";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
