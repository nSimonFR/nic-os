#!/usr/bin/env bash
# Popup in nsimon's session after nixos-upgrade switched beast to a new system
# (Home Manager included): the PRs it brought in, or "failed" from OnFailure.
# The GitHub calls are anonymous (60/h): at most 11 per new system.
user=nsimon
repo=nSimonFR/nic-os
api=https://api.github.com/repos/$repo
state=/var/lib/beast-upgrade-notify

popup() {
  local uid
  uid=$(id -u "$user")
  [ -S "/run/user/$uid/bus" ] || return 1 # not logged in
  runuser -u "$user" -- env DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
    notify-send -a nic-os "$@"
}

if [ "${1:-}" = failed ]; then
  popup -u critical "BeAsT rebuild failed" "journalctl -u nixos-upgrade" || true
  exit 0
fi

mkdir -p "$state"
system=$(readlink -f /run/current-system)
[ "$system" = "$(cat "$state/system" 2>/dev/null)" ] && exit 0

new=$(nix flake metadata --json "github:$repo" | jq -r .revision) || new=""
old=$(cat "$state/rev" 2>/dev/null || true)

# One line per commit since the last popup: its PR if it has one, else its subject.
commits=""
if [ -n "$old" ] && [ -n "$new" ] && [ "$old" != "$new" ]; then
  commits=$(curl -fsS "$api/compare/$old...$new" |
    jq -r '.commits[-10:] | reverse[] | "\(.sha) \(.commit.message | split("\n")[0])"') || commits=""
fi
[ -n "$commits" ] || [ -z "$new" ] || commits="$new"

body=$(while read -r sha subject; do
  [ -n "$sha" ] || continue
  pr=$(curl -fsS "$api/commits/$sha/pulls" | jq -r '.[0] // empty | "#\(.number) \(.title)"') || pr=""
  if [ -n "$pr" ]; then echo "$pr"; else echo "${sha:0:7} $subject"; fi
done <<<"$commits" | awk '!seen[$0]++')

if popup "BeAsT rebuilt" "${body:-new system, no commit info}"; then
  echo "$system" >"$state/system"
  [ -z "$new" ] || echo "$new" >"$state/rev"
fi
