#!/usr/bin/env bash
# Usage: mac-desktop-setup <config.json>   (written by hosts/nbookpro/desktop.nix)
# Starts the login apps that aren't running, sets the default browser and writes
# the Spaces app bindings. Safe to rerun.
cfg=$1
log() { echo "$(date '+%F %T') $*"; }
notify() {
  /usr/bin/osascript -e "display notification \"$1\" with title \"mac-desktop-setup\"" 2>/dev/null || true
}

# Login apps (fixed-string match: app paths hold regex characters)
procs=$(/bin/ps -axo command=)
jq -r '.loginApps[]' "$cfg" | while IFS= read -r app; do
  [ -d "$app" ] || {
    log "missing: $app"
    continue
  }
  grep -qF "$app/Contents/MacOS/" <<<"$procs" || {
    log "starting $app"
    /usr/bin/open -g "$app" || true
  }
done

# Default browser (macOS asks to confirm the change once)
browser=$(jq -r '.browser' "$cfg")
current=$(defaultbrowser || true)
if ! grep -qx "\* $browser" <<<"$current"; then
  log "default browser → $browser"
  defaultbrowser "$browser" || true
fi

# Spaces bindings: desktop number → that desktop's UUID on the main display.
spaces=$(/usr/bin/defaults export com.apple.spaces - | /usr/bin/plutil -convert json -o - - 2>/dev/null || echo '{}')
uuids=$(jq -c '[.SpacesDisplayConfiguration["Management Data"].Monitors[]?
  | select(."Display Identifier" == "Main") | .Spaces[]? | .uuid]' <<<"$spaces")
have=$(jq 'length' <<<"$uuids")
want=$(jq -r '.desktopCount' "$cfg")
if [ "$have" -lt "$want" ]; then
  log "only $have desktops, $want expected"
  notify "Only $have desktops: add $((want - have)) in Mission Control, then run mac-desktop-setup again."
fi
jq -r '.spaceBindings | to_entries[] | .key as $n | .value[] | "\($n) \(.)"' "$cfg" |
  while read -r n bundle; do
    uuid=$(jq -r --argjson i "$((n - 1))" '.[$i] // empty' <<<"$uuids")
    if [ "$n" -gt "$have" ]; then
      log "desktop $n missing, $bundle left unbound"
      continue
    fi
    cur=$(jq -r --arg b "$bundle" '."app-bindings"[$b] // "unset"' <<<"$spaces")
    if [ "$cur" != "$uuid" ]; then
      log "binding $bundle → desktop $n"
      /usr/bin/defaults write com.apple.spaces app-bindings -dict-add "$bundle" "$uuid"
    fi
  done
