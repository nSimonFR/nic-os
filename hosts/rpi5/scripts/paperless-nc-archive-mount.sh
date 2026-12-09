# shellcheck shell=bash
# Mount Paperless' originals into Nextcloud as a read-only Local external storage.
# Idempotent. Env: OCC, ARCHIVE_DIR, ARCHIVE_MOUNT, NC_USER, NC_FILES (the
# user's files dir on disk), NC_URL + NC_HOST (Nextcloud's vhost), STALE_MOUNTS (newline-separated mount
# points to delete, e.g. the retired Papra archive), FAVORITES
# (newline-separated folders to star, so Nextcloud lists them first).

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
  # A plain folder of that name would hide under the mount: take its place
  # only while it is empty.
  local_dir="$NC_FILES/$ARCHIVE_MOUNT"
  if [ -d "$local_dir" ]; then
    rmdir "$local_dir" || {
      echo "$local_dir is not empty: move its files before mounting there" >&2
      exit 1
    }
    "$OCC" files:scan --path "/$NC_USER/files" --shallow --quiet
  fi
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

# Star the folders. The DAV call needs an app password: a throwaway one.
[ -n "${FAVORITES:-}" ] || exit 0
token_name=paperless-favorites
drop_tokens() {
  "$OCC" user:auth-tokens:list "$NC_USER" --output=json 2>/dev/null |
    jq -r --arg n "$token_name" '.[] | select(.name == $n) | .id' |
    while read -r id; do "$OCC" user:auth-tokens:delete "$NC_USER" "$id" >/dev/null; done
}
drop_tokens
trap drop_tokens EXIT
# occ prints CRLF; an app password is 72 characters.
token=$("$OCC" user:auth-tokens:add --name "$token_name" -n "$NC_USER" | tr -d '\r' | tail -1)
[ "${#token}" -eq 72 ] || {
  echo "could not create an app password to star folders" >&2
  exit 1
}
while IFS= read -r folder; do
  [ -n "$folder" ] || continue
  path=$(jq -rn --arg p "$folder" '$p | @uri')
  # The inbox watcher creates INGEST on its first run, which can come after
  # this one: create a missing folder first (405 when it exists).
  curl -sS -o /dev/null -u "$NC_USER:$token" -X MKCOL -H "Host: $NC_HOST" \
    "$NC_URL/remote.php/dav/files/$NC_USER/$path" || true
  curl -fsS -o /dev/null -u "$NC_USER:$token" -X PROPPATCH -H "Host: $NC_HOST" \
    -H 'Content-Type: application/xml' \
    --data '<?xml version="1.0"?><d:propertyupdate xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:set><d:prop><oc:favorite>1</oc:favorite></d:prop></d:set></d:propertyupdate>' \
    "$NC_URL/remote.php/dav/files/$NC_USER/$path" &&
    echo "starred /$folder" || echo "could not star /$folder" >&2
done <<<"$FAVORITES"
