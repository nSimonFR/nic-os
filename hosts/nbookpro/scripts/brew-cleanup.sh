#!/usr/bin/env bash
# brew-cleanup <Brewfile> <max>: uninstalls (no zap) what the Brewfile no longer
# lists; more than <max> items means a broken Brewfile or an unlisted app: skip.
export HOMEBREW_NO_AUTO_UPDATE=1
# Without --force it only lists; it exits 1 when it has something to remove.
plan=$(brew bundle cleanup --file="$1" 2>&1 || true)
if grep -q '^Error:' <<<"$plan"; then
  echo "warning: brew cleanup skipped: $(grep -m1 '^Error:' <<<"$plan")" >&2
  exit 0
fi
mapfile -t items < <(grep -E '^[a-z0-9@._/+-]+$' <<<"$plan" || true) # headers have spaces
[ "${#items[@]}" -eq 0 ] && exit 0
if [ "${#items[@]}" -gt "$2" ]; then
  echo "warning: brew cleanup would remove ${#items[@]} items, skipped: ${items[*]}" >&2
  exit 0
fi
echo "brew cleanup: removing ${items[*]}" >&2
brew bundle cleanup --file="$1" --force
