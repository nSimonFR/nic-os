#!/usr/bin/env bash
# t3-version-watch — warn when the running T3 Code server is older than the
# installed app. A deploy swaps the app on disk but not the process: the old
# server keeps answering, and the phone then lists none of the Mac's sessions.
#
# Env: T3_APPS_DIR (default ~/Applications/Home Manager Apps), AGENT_NOTIFY (bin).
# Always exits 0; warns once per (running, installed) pair.
set -u

apps_dir=${T3_APPS_DIR:-$HOME/Applications/Home Manager Apps}
runtime=$HOME/.t3/userdata/server-runtime.json
state=${XDG_STATE_HOME:-$HOME/.local/state}/t3-version-watch.last

[ -f "$runtime" ] || exit 0
pid=$(jq -r '.pid // empty' "$runtime")
running=$(jq -r '.serverVersion // empty' "$runtime")
# A stale runtime file with no live process means T3 is closed: nothing to compare.
{ [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } || exit 0

installed=''
for app in "$apps_dir"/T3\ Code*.app; do
  [ -d "$app" ] || continue
  installed=$(/usr/bin/defaults read "$app/Contents/Info" CFBundleShortVersionString 2>/dev/null)
  break
done

if [ -z "$running" ] || [ -z "$installed" ] || [ "$running" = "$installed" ]; then
  rm -f "$state"
  exit 0
fi

pair="$running->$installed"
[ "$(cat "$state" 2>/dev/null)" = "$pair" ] && exit 0
mkdir -p "$(dirname "$state")"
printf '%s' "$pair" >"$state"

msg="T3 Code tourne en $running mais $installed est installé : redémarre l'app, sinon le téléphone ne voit pas les sessions du Mac."
echo "$(date '+%F %T') $msg"
/usr/bin/osascript -e "display notification \"$msg\" with title \"T3 Code\"" 2>/dev/null || true
[ -n "${AGENT_NOTIFY:-}" ] && "$AGENT_NOTIFY" --source t3-version-watch --project t3code --message "$msg" --immediate </dev/null
exit 0
