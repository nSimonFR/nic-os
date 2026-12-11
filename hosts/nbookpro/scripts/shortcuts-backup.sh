#!/usr/bin/env bash
# shortcuts-backup <repo url>: run by shortcuts-copy once the snapshot exists.
# Exports it into a clone of the repo and pushes any change as nSimonFR-ai.
state="$HOME/.local/state/shortcuts-backup"
repo="$state/repo"
GH_TOKEN=$(gh auth token --user nSimonFR-ai)
export GH_TOKEN
g() { git -C "$repo" -c credential.helper= -c credential.helper='!gh auth git-credential' "$@"; }

if [ ! -d "$repo/.git" ]; then
  git -c init.defaultBranch=main -c credential.helper='!gh auth git-credential' clone -q "$1" "$repo"
fi
g pull -q --rebase 2>/dev/null || true # an empty repo has nothing to pull
shortcuts-export "$state/Shortcuts.sqlite" "$repo/shortcuts"
rm -f "$state/Shortcuts.sqlite"
g add -A
if g diff --cached --quiet; then exit 0; fi
g -c commit.gpgsign=false -c user.name=nSimonFR-ai -c user.email=nSimonFR-ai@users.noreply.github.com \
  commit -q -m "shortcuts: $(g diff --cached --name-only | sed 's#^shortcuts/##; s#\.plist$##' | paste -sd, - | cut -c1-200)"
g push -q origin HEAD
echo "$(date '+%F %T') pushed $(g rev-parse --short HEAD)"
