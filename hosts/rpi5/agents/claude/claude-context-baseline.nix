# Hourly alert when new Claude Code sessions start with too much context: the cost of their
# first request (system prompt, CLAUDE.md, MCP schemas, skills). On 2026-08-17 a server-side
# change took it from ~50k to ~134k tokens with no error, only constant compaction.
# On demand: `sudo systemctl start claude-context-baseline`, then its journal.
# Code: hosts/rpi5/scripts/lib/nicos_scripts/claude/context_baseline.py.
{
  config,
  pkgs,
  telegramChatId,
  ...
}:
let
  # The self-updating alerter (send-once / edit-in-place / resolve), same seam as
  # monitoring.nix. Correct here rather than the one-shot `send` because this is a
  # condition that CLEARS: deny the offending connector, the next session's
  # baseline drops, and the following empty body resolves the message.
  telegramAlert = (import ../../../../shared/notify.nix { inherit pkgs; }).alert {
    tokenFile = config.age.secrets.telegram-bot-token.path;
    chatId = telegramChatId;
    name = "telegram-alert-context-baseline";
  };
in
{
  systemd.services.claude-context-baseline = {
    description = "Alert when Claude sessions start with too much baseline context";
    # Runs as root: the transcripts under /home/nsimon/.claude/projects are the
    # user's, and the bot token is an age secret readable only by root. Hence no
    # ProtectHome — reading $HOME is the entire job.
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.nicos-scripts}/bin/claude-context-baseline";
      NoNewPrivileges = true;
      Environment = [
        "CTXB_PROJECTS_DIR=/home/nsimon/.claude/projects"
        # 100k of a 200k window leaves half the context for actual work. The
        # observed states are ~50k (healthy) and ~134k (broken), so this sits in
        # the empty middle — far from both, and it does not need re-tuning if the
        # healthy baseline drifts by a few thousand tokens.
        "CTXB_THRESHOLD=100000"
        # One timer period plus slack, so a late run still covers the gap.
        "CTXB_LOOKBACK=5400"
        "CTXB_ALERT=${telegramAlert}"
        "CTXB_DRY_RUN=0"
      ];
    };
  };

  systemd.timers.claude-context-baseline = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # 15min after boot: the bridge starts at 1min and its anchor session needs
      # to have made its first request before there is anything to measure.
      OnBootSec = "15min";
      OnUnitActiveSec = "1h";
      Persistent = true;
    };
  };
}
