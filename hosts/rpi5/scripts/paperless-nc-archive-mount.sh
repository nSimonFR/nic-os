# shellcheck shell=bash
# Mount Paperless' originals into Nextcloud as a read-only Local external storage.
# Idempotent. Env: OCC, ARCHIVE_DIR, ARCHIVE_MOUNT, NC_USER, STALE_MOUNTS
# (newline-separated mount points to delete, e.g. the retired Papra archive).

find_mount() {
  "$OCC" files_external:list --output=json 2>/dev/null |
    jq -r --arg mp "/$ARCHIVE_MOUNT" 'map(select(.mount_point == $mp)) | .[0].mount_id // empty'
}

"$OCC" app:enable files_external >/dev/null

# Drop retired mounts, and mounts of this archive under another name.
"$OCC" files_external:list --output=json 2>/dev/null |
  jq -r --arg mp "/$ARCHIVE_MOUNT" --arg dir "$ARCHIVE_DIR" --arg stale "${STALE_MOUNTS:-}" \
    '($stale | split("\n") | map(select(. != "") | "/" + .)) as $old
     | .[]
     | select((.configuration.datadir == $dir and .mount_point != $mp)
              or (.mount_point as $m | $old | any(.[]; . == $m)))
     | .mount_id' |
  while read -r stale; do
    "$OCC" files_external:delete --yes "$stale" >/dev/null
    echo "removed stale archive mount $stale"
  done

mount_id=$(find_mount)
if [ -z "$mount_id" ]; then
  "$OCC" files_external:create "/$ARCHIVE_MOUNT" local null::null -c "datadir=$ARCHIVE_DIR" >/dev/null
  mount_id=$(find_mount)
fi
if [ -z "$mount_id" ]; then
  echo "could not create the /$ARCHIVE_MOUNT external mount" >&2
  exit 1
fi

# The real guarantee is POSIX (paperless:paperless, group read-only, php-fpm in
# that group); readonly stops the UI offering edits it cannot perform.
"$OCC" files_external:applicable --add-user "$NC_USER" "$mount_id" >/dev/null
"$OCC" files_external:option "$mount_id" readonly true >/dev/null
echo "archive mounted at /$ARCHIVE_MOUNT (mount $mount_id), read-only, for $NC_USER"
