#!/usr/bin/env bash
# Usage: mac-doctor <desktop config.json> <signing identity>
# Health check after a new install or a machine move: one line per check, ✗ lines
# say what to do. Read-only. Exit status = number of failed checks.
cfg=$1
id=$2
fails=0
# Fixed-string match on running commands (app paths hold regex characters).
running() {
  local procs
  procs=$(/bin/ps -axo command=)
  grep -qF "$1/Contents/MacOS/" <<<"$procs"
}
ok() { printf '\033[32m✓\033[0m %s\n' "$1"; }
ko() {
  printf '\033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '    → %s\n' "$2"
  fails=$((fails + 1))
}
check() { # check <label> <fix hint> <command...>
  local label=$1 hint=$2
  shift 2
  if "$@" >/dev/null 2>&1; then ok "$label"; else ko "$label" "$hint"; fi
}
section() { printf '\n%s\n' "$1"; }

section "Network"
check "tailmux daemon running" "sudo launchctl kickstart -k system/org.nixos.tailmux (never from an agent session: its API route goes through it)" \
  /usr/bin/pgrep -qf "tailmux up"
check "rpi5 reachable over ssh" "tailmux status; fresh tailnet login, then re-pin the node's old IP in the admin console" \
  /usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=5 rpi5 true

section "Logins (the Keychain does not move between Macs)"
gh_out=$(gh auth status 2>&1 || true)
n=$(grep -c "Logged in to github.com" <<<"$gh_out" || true)
if [ "$n" -ge 2 ]; then ok "gh: $n accounts"; else ko "gh: $n account(s)" "gh auth login (both accounts)"; fi
check "Claude Code logged in" "claude, then /login" \
  /usr/bin/security find-generic-password -s "Claude Code-credentials"
check "Codex logged in" "codex login" test -s "$HOME/.codex/auth.json"
check "GPG secret keys present" "copy ~/.gnupg from the old Mac" \
  bash -c 'gpg -K --with-colons 2>/dev/null | grep -q "^sec"'
check "gpg-agent-launch job loaded" "a gpg-agent started from an agent shell can't save to the Keychain: gpgconf --kill gpg-agent, the job restarts it" \
  /bin/launchctl print "gui/$(id -u)/org.nix-community.home.gpg-agent-launch"
atuin_out=$(atuin status 2>/dev/null || true)
if grep -qi "last sync.*1970" <<<"$atuin_out" || [ -z "$atuin_out" ]; then
  ko "atuin synced" "atuin login, then atuin sync"
else ok "atuin synced"; fi

section "Apps"
# HOMEBREW_BUNDLE_FILE comes from nix-darwin's global Brewfile.
brew_args=(bundle check --verbose)
[ -n "${HOMEBREW_BUNDLE_FILE:-}" ] || brew_args+=(--global)
brew_out=$(/opt/homebrew/bin/brew "${brew_args[@]}" 2>&1 || true)
if grep -q "dependencies are satisfied" <<<"$brew_out"; then ok "Brewfile satisfied"; else
  ko "Brewfile not satisfied:" "brew bundle install, or a deploy; App Store apps and pkg casks: brew-install-skipped"
  grep '^→' <<<"$brew_out" | sed 's/^/    /' || true
fi
running_t3=$(/usr/bin/pgrep -lf 'MacOS/T3 Code' | head -1 || true)
if [ -d "/Applications/T3 Code.app" ]; then
  ko "stray /Applications/T3 Code.app" "move it to the Trash: same bundle id as the nic-os build, it can run instead"
elif [ -n "$running_t3" ] && ! grep -q "Home Manager Apps" <<<"$running_t3"; then
  ko "T3 is not the Home Manager build" "quit it, open ~/Applications/Home Manager Apps/T3 Code (Beta).app"
else ok "T3: Home Manager build"; fi
while IFS= read -r app; do
  name=$(basename "$app" .app)
  if [ ! -d "$app" ]; then
    ko "$name not installed" "brew-install-skipped, or check homebrew.nix"
  elif ! running "$app"; then
    ko "$name not running" "mac-desktop-setup $cfg"
  else ok "$name running"; fi
done < <(jq -r '.loginApps[]' "$cfg")

section "Permissions (System Settings → Privacy & Security)"
lsof_out=$(/usr/sbin/lsof -c mautrix-imessage 2>/dev/null || true)
if grep -q chat.db <<<"$lsof_out"; then ok "mautrix-imessage reads chat.db"; else
  ko "mautrix-imessage can't read chat.db" "Full Disk Access for ~/.local/libexec/mautrix-imessage/mautrix-imessage, sign in to Messages, check ~/Library/Logs/mautrix-imessage.log"
fi
if /usr/bin/security find-certificate -c "$id" >/dev/null 2>&1; then ok "signing identity \"$id\""; else
  ko "no signing identity \"$id\"" "create it (docs/mac-transfer.md), else TCC grants on nix-built apps break at every rebuild"
fi
echo "    by hand: Accessibility (Thaw, Raycast, Rocket, Maccy, T3), Screen Recording (Thaw, T3), Full Disk Access (mautrix)"

section "Desktop"
spaces=$(/usr/bin/defaults export com.apple.spaces - | /usr/bin/plutil -convert json -o - - 2>/dev/null || echo '{}')
have=$(jq '[.SpacesDisplayConfiguration["Management Data"].Monitors[]? | select(."Display Identifier" == "Main") | .Spaces[]?] | length' <<<"$spaces")
want=$(jq -r '.desktopCount' "$cfg")
if [ "$have" -ge "$want" ]; then ok "$have desktops"; else ko "$have desktops, $want expected" "add them in Mission Control, then mac-desktop-setup $cfg"; fi
browser=$(jq -r '.browser' "$cfg")
current=$(defaultbrowser 2>/dev/null || true)
if grep -qx "\* $browser" <<<"$current"; then ok "default browser: $browser"; else ko "default browser is not $browser" "mac-desktop-setup $cfg"; fi

section "Deploy"
if [ -L /run/current-system ]; then ok "system: $(readlink /run/current-system)"; fi
echo
if [ "$fails" -eq 0 ]; then echo "all good"; else echo "$fails check(s) failed"; fi
exit "$fails"
