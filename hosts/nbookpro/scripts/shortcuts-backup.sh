#!/usr/bin/env bash
# shortcuts-backup <repo url>: run by shortcuts-copy once the snapshot exists.
# Exports it into a clone of the repo and pushes any change as nSimonFR-ai.
state="$HOME/.local/state/shortcuts-backup"
repo="$state/repo"
GH_TOKEN=$(gh auth token --user nSimonFR-ai)
export GH_TOKEN
g() { git -C "$repo" -c core.quotePath=false -c credential.helper= -c credential.helper='!gh auth git-credential' "$@"; }

if [ ! -d "$repo/.git" ]; then
  git -c init.defaultBranch=main -c credential.helper='!gh auth git-credential' clone -q "$1" "$repo"
fi
# The Mac is the only writer: realign on the remote, never rebase.
g fetch -q origin
if g rev-parse -q --verify origin/main >/dev/null; then
  g checkout -q -B main origin/main
fi
shortcuts-export "$state/Shortcuts.sqlite" "$repo/shortcuts"
rm -f "$state/Shortcuts.sqlite"
g add -A
if ! g diff --cached --quiet; then
  g -c commit.gpgsign=false -c user.name=nSimonFR-ai -c user.email=nSimonFR-ai@users.noreply.github.com \
    commit -q -m "shortcuts: $(g diff --cached --name-only | sed 's#^shortcuts/##; s#\.plist$##' | paste -sd, - | cut -c1-200)"
  g push -q origin HEAD:main
fi
echo "$(date '+%F %T') ok $(g rev-parse --short HEAD)"
