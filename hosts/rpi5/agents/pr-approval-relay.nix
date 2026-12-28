# Tell the T3 thread that owns a PR when its head gets approved, so the thread follows
# the merge and the deploy (shared/skills/pr, step 5) instead of staying stopped at its
# hand-back. It polls GitHub: a T3 webhook task needs a thread of its own to run in.
#
# On-demand: sudo systemctl start pr-approval-relay
# Logic: hosts/rpi5/scripts/lib/nicos_scripts/claude/approval_relay.py
# State: ~/.local/state/pr-approval-relay/state.json. T3 delivers an approval's message
# once, so dropping an entry does not tell a thread again.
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
