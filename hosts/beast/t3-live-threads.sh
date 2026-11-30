#!/usr/bin/env bash
# Prints how many T3 Code threads on this machine are live, for the auto-poweroff
# guard (hosts/rpi5/scripts/beast-auto-poweroff.sh) and beast-idle-alert. Exits
# non-zero when it cannot tell, so callers can treat "unknown" as busy.
#
# Processes can't answer this: the provider CLI (claude, codex) stays alive in
# t3code.service's cgroup after its turn ends. So ask the server, with T3's own
# definition of live (LIVE_LISTED_THREAD_STATUSES in OrchestratorMcpService):
# queued, preparing, starting, running, waiting. "waiting" covers a turn that
# ended with a background command still running, and one blocked on an approval.
#
# `t3 thread list` is per project and the CLI cannot list projects, so the ids
# come from the state database: every project holding an undeleted, unarchived
# thread.
set -euo pipefail

unit=t3code.service
if ! systemctl -q is-active "$unit"; then
  echo 0 # no server, no threads
  exit 0
fi

user=$(systemctl show -p User --value "$unit")
if [ "$(id -un)" != "$user" ]; then
  # The guard runs as root; the CLI must run as the server's user, or it looks
  # for a server under /root/.t3. runuser -u keeps root's HOME, so set it.
  exec runuser -u "$user" -- env HOME="$(getent passwd "$user" | cut -d: -f6)" "$0" "$@"
fi

db="file:$HOME/.t3/userdata/statev2.sqlite?mode=ro"
projects=$(sqlite3 "$db" "SELECT DISTINCT project_id FROM orchestration_v2_projection_threads
  WHERE deleted_at IS NULL AND archived_at IS NULL;")

cd / # --project takes ids; keep the cwd from resolving to a project
live=0
for project in $projects; do
  n=$(t3 thread list --project "$project" --json |
    jq '[.[] | select(.status | IN("queued", "preparing", "starting", "running", "waiting"))] | length')
  live=$((live + n))
done
echo "$live"
