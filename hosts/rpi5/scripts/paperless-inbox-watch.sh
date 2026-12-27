# shellcheck shell=bash
# Feed the Nextcloud inbox folder into Paperless, then keep Nextcloud's view of
# the inbox and of the read-only archive mount current. Runs on a
# timer as root: the inbox is nextcloud-owned, the consume folder
# paperless-owned.
#
# A dropped file (subfolders included) is copied to the consume folder once,
# and removed from the inbox when Paperless holds a document with its checksum
# (filed, or a duplicate of one). A file that stays in the inbox was not filed:
# see the Paperless tasks list.
#
# Paperless and this script change files behind Nextcloud's back, so both
# folders are rescanned whenever the inbox or the archive changed.
#
# Env: PAPERLESS_INBOX, PAPERLESS_INBOX_DEST (consume folder), ARCHIVE_DIR,
#      OCC, NC_USER, NC_SCAN_FOLDERS (newline-separated folders to rescan).
set -uo pipefail

INBOX="${PAPERLESS_INBOX:?PAPERLESS_INBOX unset}"
DEST="${PAPERLESS_INBOX_DEST:?PAPERLESS_INBOX_DEST unset}"
STATE_DIR="${PAPERLESS_INBOX_STATE_DIR:-/var/lib/paperless-inbox-watch}"
STATE="$STATE_DIR/seen"
STAMP="$STATE_DIR/scanned"
MIN_AGE=10 # secs; skip files still being written

mkdir -p "$STATE_DIR" "$DEST"
touch "$STATE"
install -d -o nextcloud -g nextcloud -m 0750 "$INBOX"
now=$(date +%s)
queued=0
removed=0

in_paperless() {
  [ -n "$(runuser -u postgres -- psql -d paperless -tAc \
    "SELECT 1 FROM documents_document WHERE checksum = '$1' LIMIT 1")" ]
}

while IFS= read -r -d '' f; do
  mt=$(stat -c %Y "$f" 2>/dev/null) || continue
  [ $((now - mt)) -ge "$MIN_AGE" ] || continue # stability guard
  sha=$(sha256sum "$f" | cut -d' ' -f1)
  base=$(basename "$f")
  if in_paperless "$sha"; then
    rm -f "$f" && removed=$((removed + 1)) && echo "in Paperless, removed from inbox: $base"
    continue
  fi
  grep -q "^$sha " "$STATE" && continue # queued, not filed yet
  # Two folders can hold the same name: do not replace a file still waiting there.
  name=$base
  [ ! -e "$DEST/$name" ] || name="${sha:0:8}-$base"
  # A dotfile, so the consumer ignores it until the rename.
  tmp="$DEST/.incoming-$sha"
  if cp -f "$f" "$tmp" && chown paperless:paperless "$tmp" && mv -f "$tmp" "$DEST/$name"; then
    echo "$sha $base" >>"$STATE"
    echo "queued: $base ($sha)"
    queued=$((queued + 1))
  else
    echo "ERROR queueing: $base" >&2
    rm -f "$tmp"
  fi
done < <(find "$INBOX" -type f ! -name '.*' -print0)

# macOS clients drop ._name metadata files: drop them once name is gone. Then
# the empty subfolders left behind by filed documents.
while IFS= read -r -d '' f; do
  d=$(dirname "$f")
  b=$(basename "$f")
  [ -e "$d/${b#._}" ] || rm -f "$f"
done < <(find "$INBOX" -type f -name '._*' -print0)
find "$INBOX" -mindepth 1 -type d -empty -delete

changed=$((queued + removed))
[ -f "$STAMP" ] || changed=1
[ -n "$(find "$ARCHIVE_DIR" -newer "$STAMP" -print -quit 2>/dev/null)" ] && changed=1
if [ "$changed" != 0 ]; then
  touch "$STAMP"
  while IFS= read -r folder; do
    [ -n "$folder" ] || continue
    "$OCC" files:scan --path "/$NC_USER/files/$folder" --quiet || echo "rescan of /$folder failed" >&2
  done <<<"$NC_SCAN_FOLDERS"
fi

echo "done: $queued queued, $removed removed from the inbox"
