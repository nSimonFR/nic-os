#!/usr/bin/env bash
# Points the Dock's ~/Nextcloud tile at the CloudStorage folder it links to: the Dock
# shows a symlink as a file, not a stack (10/12). The folder name carries the server
# and account name, so it is resolved here, never written in this repo.
link="$HOME/Nextcloud"
target=
for d in "$HOME"/Library/CloudStorage/Nextcloud-*; do
  [ -d "$d" ] && target=$d
  break
done
[ -n "$target" ] || exit 0

pb=/usr/libexec/PlistBuddy
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
/usr/bin/defaults export com.apple.dock "$tmp"
changed=
i=0
while url=$("$pb" -c "Print :persistent-others:$i:tile-data:file-data:_CFURLString" "$tmp" 2>/dev/null); do
  case $url in
  "file://$link" | "file://$link/")
    "$pb" -c "Set :persistent-others:$i:tile-data:file-data:_CFURLString file://${target// /%20}/" "$tmp"
    # The bookmark still resolves to the symlink; the Dock rebuilds it from the URL.
    "$pb" -c "Delete :persistent-others:$i:tile-data:book" "$tmp" 2>/dev/null || true
    changed=1
    ;;
  esac
  i=$((i + 1))
done
if [ -n "$changed" ]; then
  /usr/bin/defaults import com.apple.dock "$tmp"
  /usr/bin/killall Dock || true
fi
