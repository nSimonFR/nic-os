#!/usr/bin/env bash
# Copy files dropped in the Nextcloud inbox folder(s) into Paperless' consume
# folder. Runs on a timer as root: the sources are nextcloud-owned, the consume
# folder paperless-owned.
#
# Sources: PAPERLESS_INBOXES, colon-separated directories.
# Dest:    PAPERLESS_INBOX_DEST, the consume folder.
#
# Originals are LEFT IN PLACE and deduped by content hash in a state file: a
# disk-level delete of a Nextcloud-tracked file leaves a ghost in Nextcloud's DB
# until an `occ files:scan`. Re-dropping a filed doc is harmless, Paperless
# rejects a duplicate checksum. Clear a source folder whenever you like.
set -uo pipefail

DEST="${PAPERLESS_INBOX_DEST:?PAPERLESS_INBOX_DEST unset}"
INBOXES="${PAPERLESS_INBOXES:?PAPERLESS_INBOXES unset}"
STATE_DIR="${PAPERLESS_INBOX_STATE_DIR:-/var/lib/paperless-inbox-watch}"
STATE="$STATE_DIR/seen"
MIN_AGE=10 # secs; skip files still being written

mkdir -p "$STATE_DIR"
touch "$STATE"
mkdir -p "$DEST"
now=$(date +%s)
count=0

process_dir() {
  local inbox="$1"
  [ -d "$inbox" ] || {
    echo "inbox not present yet: $inbox"
    return
  }
  while IFS= read -r -d '' f; do
    local mt
    mt=$(stat -c %Y "$f" 2>/dev/null) || continue
    [ $((now - mt)) -ge "$MIN_AGE" ] || continue # stability guard
    local sha
    sha=$(sha256sum "$f" | cut -d' ' -f1)
    grep -q "^$sha " "$STATE" && continue # already filed
    local base
    base=$(basename "$f")
    # A dotfile, so the consumer ignores it until the rename.
    local tmp="$DEST/.incoming-$sha"
    if cp -f "$f" "$tmp" && chown paperless:paperless "$tmp" && mv -f "$tmp" "$DEST/$base"; then
      echo "$sha $base" >>"$STATE"
      echo "filed: $base ($sha) from $inbox"
      count=$((count + 1))
    else
      echo "ERROR filing: $base" >&2
      rm -f "$tmp"
    fi
  done < <(find "$inbox" -maxdepth 1 -type f ! -name '.*' -print0)
}

IFS=':' read -ra dirs <<<"$INBOXES"
for d in "${dirs[@]}"; do
  [ -n "$d" ] && process_dir "$d"
done

echo "done: $count new file(s) queued for Paperless"
