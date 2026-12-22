#!/bin/sh
# Fallback, not used by the menu: point LAUNCHER in dist/index.js here to go back to it.
# Starts Firefox with the Deck look. $1 = Steam ID: each Steam account keeps its own logins.
# The look is copied in on every start, so updating the plugin updates it.
here=$(dirname "$(readlink -f "$0")")
profile="$HOME/.var/app/org.mozilla.firefox/deck-browser/${1:-default}"
mkdir -p "$profile/chrome" && chmod 700 "$profile"
[ -e "$profile/prefs.js" ] || cp "$here/firefox/first-run.js" "$profile/prefs.js"
cp "$here/firefox/user.js" "$profile/user.js"
cp "$here/firefox/chrome/"*.css "$profile/chrome/"
exec /usr/bin/flatpak run --env=MOZ_USE_XINPUT2=1 org.mozilla.firefox --profile "$profile"
