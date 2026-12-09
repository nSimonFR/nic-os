#!/usr/bin/env bash
# mac-desktop-setup <config.json>: starts login apps that aren't running, sets the
# default browser, writes the Spaces bindings. Safe to rerun.
cfg=$1
log() { echo "$(date '+%F %T') $*"; }

procs=$(/bin/ps -axo command=) # fixed-string match: app paths hold regex characters
while IFS= read -r app; do
  if [ -d "$app" ] && ! grep -qF "$app/Contents/MacOS/" <<<"$procs"; then
    log "starting $app"
    /usr/bin/open -g "$app" || true
  fi
done < <(jq -r '.loginApps[]' "$cfg")

browser=$(jq -r .browser "$cfg")
current=$(defaultbrowser || true)
grep -qx "\* $browser" <<<"$current" || defaultbrowser "$browser" || true

uuids=$(/usr/bin/defaults export com.apple.spaces - | /usr/bin/plutil -convert json -o - - |
  jq -c '[.SpacesDisplayConfiguration["Management Data"].Monitors[]
    | select(."Display Identifier" == "Main") | .Spaces[].uuid]')
have=$(jq length <<<"$uuids")
want=$(jq .desktopCount "$cfg")
if [ "$have" -lt "$want" ]; then
  log "$have desktops, $want expected"
  /usr/bin/osascript -e "display notification \"Add $((want - have)) desktops in Mission Control, then run mac-desktop-setup.\" with title \"Spaces\"" || true
fi
while read -r bundle n; do
  [ "$n" -le "$have" ] || continue
  /usr/bin/defaults write com.apple.spaces app-bindings -dict-add "$bundle" "$(jq -r ".[$((n - 1))]" <<<"$uuids")"
done < <(jq -r '.spaceBindings | to_entries[] | "\(.key) \(.value)"' "$cfg")
