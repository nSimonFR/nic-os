#!/usr/bin/env bash
# t3-stale-server-check <user> <installed-version> — run by darwin's postActivation
# (as root) after Home Manager swapped the T3 Code app. The old server process keeps
# answering after the swap, and the phone then lists none of the Mac's sessions
# until the app is restarted: play a sound and notify when that is the case.
#
# Env: T3_RUNTIME overrides the server-runtime.json path (tests).
# Always exits 0: a missed warning must not fail the deploy.
set -u

user=$1 installed=$2
runtime=${T3_RUNTIME:-/Users/$user/.t3/userdata/server-runtime.json}

[ -f "$runtime" ] || exit 0
pid=$(jq -r '.pid // empty' "$runtime")
running=$(jq -r '.serverVersion // empty' "$runtime")
# No live process: T3 is closed and will start on the new version.
{ [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } || exit 0
{ [ -z "$running" ] || [ "$running" = "$installed" ]; } && exit 0

msg="T3 Code tourne en $running mais $installed vient d'être installé : redémarre l'app, sinon le téléphone ne voit pas les sessions du Mac."
echo "warning: $msg" >&2

# root has no GUI session: hop into the user's.
as_user() { /bin/launchctl asuser "$(id -u "$user")" /usr/bin/sudo -u "$user" "$@"; }
as_user /usr/bin/osascript -e "display notification \"$msg\" with title \"T3 Code\"" || true
as_user /usr/bin/afplay -v 0.5 /System/Library/Sounds/Glass.aiff </dev/null >/dev/null 2>&1 &
exit 0
