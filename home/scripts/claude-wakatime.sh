#!/usr/bin/env bash
# PostToolUse hook: emit a Wakapi heartbeat tagged as the Claude Code
# editor. Wakapi dedupes heartbeats within ~2 min, so firing on every tool
# use is safe and lets time-on-task reflect real Claude activity.
# Always exits 0 — must not block Claude Code.
set +e

if ! command -v wakatime-cli >/dev/null 2>&1; then
  exit 0
fi

# Best-effort cwd from the hook input; fall back to the actual pwd.
input=$(cat 2>/dev/null)
cwd=$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)
[ -z "$cwd" ] && cwd="$PWD"

# Project = the main repo: in a linked worktree `basename "$cwd"` would name a throwaway
# project, while --git-common-dir points at the shared <repo>/.git.
gitdir=$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
case "$gitdir" in
*/.git) project=$(basename "${gitdir%/.git}") ;;
*) project=$(basename "$cwd") ;;
esac
[ -z "$project" ] && project=$(basename "$cwd")

# Keep the worktrees distinguishable one level down: wakatime-cli does not
# auto-detect a branch for --entity-type app, so pass it explicitly.
branch=$(git -C "$cwd" rev-parse --abbrev-ref HEAD 2>/dev/null)

# Entity must be a path for wakatime-cli to accept it as a file: the project root.
#
# --plugin must end in "<editor>-wakatime/<ver>", or wakapi's user-agent parser
# (utils/http.go userAgentPattern) files the heartbeat under a blank editor and OS.
#
# --sync-ai-disabled: 2.26 re-parses every agent's transcripts on each --write (>30s for
# 207MB on rpi5, over the hook's 5s timeout). With it: ~50ms.
wakatime-cli \
  --write \
  --sync-ai-disabled \
  --entity "$cwd" \
  --entity-type app \
  --plugin "Claude-Code-wakatime/1.0" \
  --project "$project" \
  ${branch:+--alternate-branch "$branch"} \
  --language "Claude" \
  --category "ai coding" \
  >/dev/null 2>&1

exit 0
