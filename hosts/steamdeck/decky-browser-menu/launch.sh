#!/bin/sh
# Starts Brave full screen on our homepage. $1 = Steam ID: each Steam account keeps its own logins.
# $2 = "pad": controller mode, with tabs and stick scrolling (layouts.py, brave/pad.js).
# brave/ is copied in on every start: the sandbox can't read the plugin folder.
here=$(dirname "$(readlink -f "$0")")
base="$HOME/.var/app/com.brave.Browser/deck-browser"
profile="$base/${1:-default}"
mkdir -p "$profile/Default" "$base/ext" && chmod 700 "$base" "$profile"
[ -e "$profile/Local State" ] || cp "$here/brave-local-state.json" "$profile/Local State"
[ -e "$profile/Default/Preferences" ] || cp "$here/brave-preferences.json" "$profile/Default/Preferences"
cp "$here/brave/"* "$base/ext/"
# Homepage: the address in this account's home-url file, or start.html if there is none or it is down.
home=$(cat "$profile/home-url" 2>/dev/null)
[ -n "$home" ] && ! curl -sf -m 4 -o /dev/null "$home" && home=
[ "$2" = pad ] && pad=true || pad=false
# For the pages' scripts.
printf 'const HOME_URL = "%s", PAD = %s;\n' "$(printf %s "$home" | tr -d '"\\\n')" "$pad" >"$base/ext/settings.js"
start="file://$base/ext/start.html${home:+#$home}"
# An app window has no tabs, a normal one full screen hides them. /run/udev: to see the controller.
if $pad; then
  set -- --hide-crash-restore-bubble "$start"
  udev=1
else
  set -- --app="$start"
  udev=
fi
# Brave frames each page of a normal window; its Preferences file is only read at start.
$pad && python3 - "$profile/Default/Preferences" <<'E'
import json, os, sys
path = sys.argv[1]
prefs = json.load(open(path))
if prefs.setdefault("brave", {}).get("web_view_rounded_corners") is not False:
    prefs["brave"]["web_view_rounded_corners"] = False
    with open(path + ".new", "w") as f:
        json.dump(prefs, f)
    os.replace(path + ".new", path)
E
# Spatial navigation: the D-pad (arrow keys in Steam's web browser layout) moves between links.
# Game Mode has no keyring, hence the basic password store.
exec /usr/bin/flatpak run ${udev:+--filesystem=/run/udev:ro} com.brave.Browser --user-data-dir="$profile" --ozone-platform=x11 \
  --no-first-run --no-default-browser-check --password-store=basic --force-dark-mode \
  --enable-spatial-navigation --disable-features=DisableLoadExtensionCommandLineSwitch \
  --load-extension="$base/ext" --force-device-scale-factor=1.25 --start-fullscreen "$@"
