#!/usr/bin/env bash
# mac-doctor <config.json>: read-only health check after a new install or a move.
cfg=$1
fails=0
check() { # check <label> <fix> <command...>
  local label=$1 fix=$2
  shift 2
  if "$@" >/dev/null 2>&1; then echo "✓ $label"; else
    echo "✗ $label → $fix"
    fails=$((fails + 1))
  fi
}

check "tailmux running" "never restart it from an agent session" /usr/bin/pgrep -qf "tailmux up"
check "rpi5 over ssh" "fresh tailnet login, re-pin the old IP" /usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=5 rpi5 true
check "gh: 2 accounts" "gh auth login" test "$(gh auth status 2>&1 | grep -c "Logged in")" -ge 2
check "Claude Code logged in" "claude, /login" /usr/bin/security find-generic-password -s "Claude Code-credentials"
check "Codex logged in" "codex login" test -s "$HOME/.codex/auth.json"
check "GPG secret keys" "copy ~/.gnupg" grep -q "^sec" <<<"$(gpg -K --with-colons 2>/dev/null)"
check "atuin synced" "atuin login && atuin sync" grep -q "Last sync" <<<"$(atuin status 2>/dev/null | grep -v 1970)"
check "Brewfile satisfied" "brew bundle install; brew-install-skipped" grep -q "satisfied" <<<"$(/opt/homebrew/bin/brew bundle check 2>&1)"
check "no stray /Applications/T3 Code.app" "trash it: same bundle id, it runs instead of the nix build" test ! -e "/Applications/T3 Code.app"
check "mautrix-imessage reads chat.db" "Full Disk Access for ~/.local/libexec/mautrix-imessage/mautrix-imessage" \
  grep -q chat.db <<<"$(/usr/sbin/lsof -c mautrix-imessage 2>/dev/null)"
check "shortcuts-backup reads Shortcuts.sqlite" "Full Disk Access for ~/.local/libexec/shortcuts-backup/shortcuts-copy" \
  test "$(tail -1 "$HOME/Library/Logs/shortcuts-backup.log" 2>/dev/null)" != "Shortcuts.sqlite not readable: Full Disk Access missing?"
check "Dock saved in nic-os" "dock-save > hosts/nbookpro/dock.json, commit" dock-save --check
check "T3 signed with the local certificate" "launchctl kickstart gui/$(id -u)/org.nix-community.home.codesign" \
  grep -q "Authority=nic-os local code signing" <<<"$(/usr/bin/codesign -dvv "$HOME/Applications/Home Manager Apps/T3 Code (Beta).app" 2>&1)"
procs=$(/bin/ps -axo command=)
while IFS= read -r app; do
  check "$(basename "$app" .app) running" mac-desktop-setup grep -qF "$app/Contents/MacOS/" <<<"$procs"
done < <(jq -r '.loginApps[]' "$cfg")
spaces=$(/usr/bin/defaults export com.apple.spaces - | /usr/bin/plutil -convert json -o - -)
have=$(jq '[.SpacesDisplayConfiguration["Management Data"].Monitors[] | select(."Display Identifier" == "Main") | .Spaces[]] | length' <<<"$spaces")
check "$have/$(jq .desktopCount "$cfg") desktops" "add them in Mission Control, then mac-desktop-setup" test "$have" -ge "$(jq .desktopCount "$cfg")"
browser=$(jq -r .browser "$cfg")
check "default browser $browser" mac-desktop-setup grep -qx "\* $browser" <<<"$(defaultbrowser)"
echo "By hand: Accessibility (Thaw, Raycast, Rocket, Maccy, T3), Screen Recording (Thaw, T3)."
exit "$fails"
