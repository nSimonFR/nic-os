#!/bin/sh
# Starts Brave full screen on our homepage. $1 = Steam ID: each Steam account keeps its own logins.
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
# For the menu's Home button. A content script, because Brave caches the background one.
printf 'const HOME_URL = "%s";\n' "$(printf %s "$home" | tr -d '"\\\n')" > "$base/ext/home-url.js"
# Spatial navigation: the D-pad (arrow keys in Steam's web browser layout) moves between links.
# Game Mode has no keyring, hence the basic password store.
exec /usr/bin/flatpak run com.brave.Browser --user-data-dir="$profile" --ozone-platform=x11 \
  --no-first-run --no-default-browser-check --password-store=basic --force-dark-mode \
  --enable-spatial-navigation --disable-features=DisableLoadExtensionCommandLineSwitch \
  --load-extension="$base/ext" --force-device-scale-factor=1.25 --start-fullscreen \
  --app="file://$base/ext/start.html${home:+#$home}"
