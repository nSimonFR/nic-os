#!/bin/sh
# Starts T3 Code's handheld web app (see build.sh) full screen in Brave. $1 = Steam ID.
# Its own profile, so it runs beside the browser and no other Steam account gets its access.
here=$(dirname "$(readlink -f "$0")")
base="$HOME/.var/app/com.brave.Browser/deck-browser"
profile="$base/${1:-default}-t3"
port=3790 # build.sh builds for this address
mkdir -p "$profile/Default" "$base/ext-t3" && chmod 700 "$base" "$profile"
[ -e "$profile/Local State" ] || cp "$here/../brave-local-state.json" "$profile/Local State"
[ -e "$profile/Default/Preferences" ] || cp "$here/preferences.json" "$profile/Default/Preferences"
cp "$here/ext/"* "$base/ext-t3/"
python3 "$here/serve.py" "$HOME/.local/share/t3-handheld" $port &
curl -s -o /dev/null --retry 20 --retry-delay 0 --retry-max-time 5 --retry-connrefused "http://localhost:$port/"
# /run/udev: without it the sandboxed browser sees no controller. No scaling: T3 sizes its own text.
exec /usr/bin/flatpak run --filesystem=/run/udev:ro com.brave.Browser --user-data-dir="$profile" \
  --ozone-platform=x11 --no-first-run --no-default-browser-check --password-store=basic \
  --disable-features=DisableLoadExtensionCommandLineSwitch --load-extension="$base/ext-t3" \
  --force-dark-mode --force-device-scale-factor=1 --start-fullscreen --app="http://localhost:$port/${T3_PATH:-}"
