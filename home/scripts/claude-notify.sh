#!/usr/bin/env bash
# Claude Code -> Telegram notification gate, one mode per hook ($1):
#
#   activity      UserPromptSubmit. Stamps ~/.claude/state/last-activity; no forward.
#   notification  Notification. Forwards to the aggregator only when the user has been
#                 idle for >= CLAUDE_IDLE_NOTIFY_SECONDS.
#   push          PostToolUse(PushNotification). Always forwards, flagged immediate so
#                 the aggregator flushes at once.
#
# The payload and the POST belong to shared/scripts/agent-notify.sh, reached through
# $AGENT_NOTIFY, which the wrapper in home/claude.nix sets.
#
# Always exits 0: a hook must never block the agent.
set +e

STATE_DIR="${HOME}/.claude/state"
ACTIVITY_FILE="${STATE_DIR}/last-activity"
# "super idle" threshold; override with CLAUDE_IDLE_NOTIFY_SECONDS. Default 15m.
IDLE_THRESHOLD="${CLAUDE_IDLE_NOTIFY_SECONDS:-900}"

mode="$1"
now=$(date +%s)

if [ "$mode" = "activity" ]; then
  mkdir -p "$STATE_DIR" 2>/dev/null
  printf '%s' "$now" >"$ACTIVITY_FILE" 2>/dev/null
  exit 0
fi

payload=$(cat 2>/dev/null)

if [ "$mode" = "notification" ]; then
  # Idle gate. A missing stamp (no prompt yet on this host) fails open so we
  # never silently lose the first notification of a fresh session.
  if [ -f "$ACTIVITY_FILE" ]; then
    last=$(cat "$ACTIVITY_FILE" 2>/dev/null)
    [ -z "$last" ] && last=0
    if [ "$((now - last))" -lt "$IDLE_THRESHOLD" ]; then
      exit 0
    fi
  fi
  # `.message` is where the Notification hook puts its text…
  message=$(printf '%s' "$payload" | jq -r '.message // empty' 2>/dev/null)
  source="Claude Code"
  set --
elif [ "$mode" = "push" ]; then
  # …whereas PushNotification nests it under the tool input, so neither can be
  # left to agent-notify.sh's own `.message` default.
  message=$(printf '%s' "$payload" | jq -r '.tool_input.message // empty' 2>/dev/null)
  source="Claude PushNotification"
  set -- --immediate
else
  exit 0
fi

if [ -z "${AGENT_NOTIFY:-}" ] || [ ! -x "$AGENT_NOTIFY" ]; then
  echo "claude-notify: AGENT_NOTIFY unset or not executable; dropping notification" >&2
  exit 0
fi

# `cwd` is still read from the payload here rather than left to agent-notify.sh,
# because that stdin has already been consumed above.
printf '%s' "$payload" | "$AGENT_NOTIFY" --source "$source" --message "$message" "$@"
exit 0
