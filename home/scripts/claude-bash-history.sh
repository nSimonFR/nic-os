#!/usr/bin/env bash
# PostToolUse hook for the Bash tool: records each command Claude Code runs into atuin,
# synced but out of the human's recall. dotfiles/atuin.toml needs both handles for that:
#   * filter_mode = "host": a separate ATUIN_HOST_NAME (resolved client-side, at record
#     time) keeps the commands off every real machine's history (NSI-75);
#   * workspace = true: inside a git repo atuin filters by repo whatever the host, so the
#     recorded cwd is a sentinel outside any repo (~/.claude/bash).
# Read them with: atuin search --filter-mode global --cwd ~/.claude/bash
# Always exits 0: it must not block Claude Code.
export ATUIN_HOST_NAME="claude-code"
SENTINEL="${HOME}/.claude/bash"
SESSION_FILE="${HOME}/.claude/.atuin-session"
mkdir -p "$SENTINEL" 2>/dev/null

# Per-Claude-session UUID so all calls in one session group together.
if [ ! -s "$SESSION_FILE" ]; then
  atuin uuid >"$SESSION_FILE" 2>/dev/null || exit 0
fi
ATUIN_SESSION=$(cat "$SESSION_FILE" 2>/dev/null) || exit 0
[ -z "$ATUIN_SESSION" ] && exit 0
export ATUIN_SESSION

cmd=$(jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
[ -z "$cmd" ] && exit 0

HID=$(cd "$SENTINEL" && atuin history start -- "$cmd" 2>/dev/null) || exit 0
[ -z "$HID" ] && exit 0
atuin history end --exit 0 "$HID" >/dev/null 2>&1
exit 0
