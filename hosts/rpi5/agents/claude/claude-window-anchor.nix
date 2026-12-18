# Start the Trusk account's 5h usage window at 07:00 / 12:00 / 17:00, so a 08:30–12:00 +
# 13:30–20:00 day splits ~3.5h / 3.5h / 3h across three budgets. If a window is
# still open at an anchor, the run sleeps until it resets and pings then.
#
# Separate from claude-token-refresh on purpose: that one runs `claude auth
# status`, which refreshes the token without a model call or a usage window.
#
# On-demand: sudo systemctl start claude-window-anchor
# Logic: hosts/rpi5/scripts/lib/nicos_scripts/claude/window_anchor.py
{ pkgs, username, ... }:
{
  systemd.services.claude-window-anchor = {
    description = "Anchor the Claude 5h usage window to fixed times of day";
    serviceConfig = {
      Type = "oneshot";
      User = username;
      Group = "users";
      ExecStart = "${pkgs.nicos-scripts}/bin/claude-window-anchor";
      # Sleeps until an open window resets: under 5h by construction.
      TimeoutStartSec = "5h 15min";
      Environment = [
        "HOME=/home/${username}"
        "PATH=/etc/profiles/per-user/${username}/bin:/run/current-system/sw/bin:/usr/bin:/bin"
        # `claude-trusk` pings with Trusk's long-lived `setup-token` token, so the
        # window anchored is the one Trusk work burns, not the personal Pro one.
        # ANTHROPIC_BASE_URL goes straight to Anthropic: the gate would bill acct1.
        # That token lacks the scope the usage endpoint needs, so the ping goes
        # out blind one minute after each anchor (window_anchor.py).
        # `--setting-sources ""` keeps settings out.
        "ANCHOR_CLAUDE=claude-trusk"
        "ANCHOR_READ_USAGE=0"
        "ANTHROPIC_BASE_URL=https://api.anthropic.com"
        "ANCHOR_DAY_START=07:00"
        "ANCHOR_DAY_END=20:00"
        "ANCHOR_DRY_RUN=0"
      ];
    };
  };

  systemd.timers.claude-window-anchor = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = [
        "*-*-* 07:00:00"
        "*-*-* 12:00:00"
        "*-*-* 17:00:00"
      ];
      # Catch-up after a reboot is safe: the script skips pings outside 07:00–20:00.
      Persistent = true;
    };
  };
}
