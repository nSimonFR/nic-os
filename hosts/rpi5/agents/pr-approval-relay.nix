# Tell the T3 thread that owns a PR when its head gets approved, so the thread follows
# the merge and the deploy (shared/skills/pr, step 5) instead of staying stopped at its
# hand-back. A timer, not a GitHub webhook: T3's webhook tasks need a thread to run in,
# and the PR's owner can be on any linked T3 host.
#
# On-demand: sudo systemctl start pr-approval-relay
# Logic: hosts/rpi5/scripts/lib/nicos_scripts/claude/approval_relay.py
# Tell a thread again: drop the head's entry from ~/.local/state/pr-approval-relay/state.json.
{ pkgs, username, ... }:
{
  systemd.services.pr-approval-relay = {
    description = "Tell the owning T3 thread when a PR gets approved";
    after = [
      "t3code.service"
      "t3-mcp-token.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      User = username;
      Group = "users";
      ExecStart = "${pkgs.nicos-scripts}/bin/pr-approval-relay";
      TimeoutStartSec = "5min";
      Environment = [
        "HOME=/home/${username}"
        # gh from the user profile: the OneCLI-brokered one (hosts/rpi5/home.nix).
        "PATH=/etc/profiles/per-user/${username}/bin:/run/current-system/sw/bin"
        "RELAY_DRY_RUN=0"
      ];
    };
  };

  systemd.timers.pr-approval-relay = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitInactiveSec = "2min";
    };
  };
}
