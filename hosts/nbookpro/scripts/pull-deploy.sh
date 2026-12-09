#!/usr/bin/env bash
# Usage: pull-deploy <owner/repo> <darwin host> <grace seconds>   (as root)
repo=$1
host=$2
grace=$3
state=/var/lib/pull-deploy
mkdir -p "$state"
log() { echo "$(date '+%F %T') $*"; }

[ -e "$state/paused" ] && exit 0

sha=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github.sha' \
  "https://api.github.com/repos/$repo/commits/main") || exit 0
[ "$(cat "$state/done" 2>/dev/null)" = "$sha" ] && exit 0

# First sight of this commit: give CI its grace period.
read -r seen_sha seen_at 2>/dev/null <"$state/seen" || true
if [ "${seen_sha:-}" != "$sha" ]; then
  echo "$sha $(date +%s)" >"$state/seen"
  exit 0
fi
[ $(($(date +%s) - seen_at)) -lt "$grace" ] && exit 0

flake="github:$repo/$sha#darwinConfigurations.$host.config.system.build.toplevel"
out=$(nix eval --accept-flake-config --raw "$flake.outPath") || {
  log "eval of $sha failed"
  echo "$sha" >"$state/done"
  exit 0
}
if [ "$(readlink /run/current-system)" = "$out" ]; then
  echo "$sha" >"$state/done"
  exit 0
fi

log "$sha not deployed after ${grace}s: building $out locally"
# Marked done before activating: a broken commit is tried once, not every 15 min.
echo "$sha" >"$state/done"
nix build --accept-flake-config --no-link "$flake" || {
  log "build failed"
  exit 0
}
nix-env -p /nix/var/nix/profiles/system --set "$out"
if "$out/activate"; then log "activated $out"; else log "activation of $out failed"; fi
