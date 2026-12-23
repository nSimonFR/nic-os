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
# App Store apps are never removed here (activation skips them): an App Store copy
# of a cask (Slack, 09/12) would go with nothing in the Brewfile to bring it back.
if grep -q '^Would uninstall Mac App Store apps:' <<<"$plan"; then
  echo "warning: brew cleanup skipped: it would remove App Store apps:" >&2
  awk '/^Would uninstall Mac App Store apps:$/{f=1;next} /^(Would|Run) /{f=0} f' <<<"$plan" >&2
  exit 0
fi
# Items: the lines under each "Would uninstall …:" / "Would untap:" header. The
# "Would `brew cleanup`:" section only lists old downloads.
mapfile -t items < <(awk '/^Would (uninstall .*|untap):$/{f=1;next} /^(Would|Run) /{f=0} f && NF' <<<"$plan")
[ "${#items[@]}" -eq 0 ] && exit 0
if [ "${#items[@]}" -gt "$2" ]; then
  echo "warning: brew cleanup would remove ${#items[@]} items, skipped: ${items[*]}" >&2
  exit 0
fi
echo "brew cleanup: removing ${items[*]}" >&2
brew bundle cleanup --file="$1" --force
