#!/usr/bin/env bash
# Usage: brew-cleanup <Brewfile> <max removals>
# Uninstalls (no zap) what the Brewfile no longer lists, unless the list is longer than
# <max>. Every run logs the list to ~/Library/Logs/brew-cleanup.log.
brewfile=$1
max=$2
log="$HOME/Library/Logs/brew-cleanup.log"
mkdir -p "$(dirname "$log")"

export HOMEBREW_NO_AUTO_UPDATE=1
# Without --force, `brew bundle cleanup` only prints what it would remove.
if ! plan=$(brew bundle cleanup --file="$brewfile" 2>&1); then
  # It exits 1 when it has something to remove, so only an error line counts.
  if grep -q '^Error:' <<<"$plan"; then
    echo "== $(date '+%F %T') cleanup check failed: $(grep -m1 '^Error:' <<<"$plan")" >>"$log"
    echo "warning: brew cleanup skipped: $(grep -m1 '^Error:' <<<"$plan")" >&2
    exit 0
  fi
fi
# Item lines are bare names; headers and hints contain spaces.
mapfile -t items < <(printf '%s\n' "$plan" | grep -E '^[a-z0-9@._/+-]+$' || true)
count=${#items[@]}

{
  echo "== $(date '+%F %T') $count to remove"
  if [ "$count" -gt 0 ]; then printf '  %s\n' "${items[@]}"; fi
} >>"$log"

if [ "$count" -eq 0 ]; then
  exit 0
fi
if [ "$count" -gt "$max" ]; then
  echo "warning: brew cleanup would remove $count items (more than $max), skipped:" >&2
  printf '  %s\n' "${items[@]}" >&2
  echo "  declare them in homebrew.nix, or remove them by hand (list in $log)" >&2
  exit 0
fi
echo "brew cleanup: removing ${items[*]}" >&2
brew bundle cleanup --file="$brewfile" --force
