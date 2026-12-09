#!/usr/bin/env bash
# Usage: mac-codesign <identity> <app or binary>...
# Signs each path with <identity> unless it already carries it. TCC then keys its
# grants to the certificate instead of the build's hash, so they survive rebuilds.
# No identity in the keychain: does nothing (paths stay ad-hoc signed).
id=$1
shift
if ! /usr/bin/security find-certificate -c "$id" >/dev/null 2>&1; then
  echo "$(date '+%F %T') no \"$id\" certificate in the keychain; nothing signed"
  exit 0
fi
for p in "$@"; do
  [ -e "$p" ] || continue
  # Captured first: grep -q under pipefail can fail the pipeline (SIGPIPE).
  info=$(/usr/bin/codesign -dv --verbose=2 "$p" 2>&1 || true)
  if grep -qF "Authority=$id" <<<"$info"; then
    continue
  fi
  echo "$(date '+%F %T') signing $p"
  args=(--force --sign "$id")
  case $p in
  *.app) args+=(--deep) ;;
  *) args+=(--identifier "$(basename "$p")") ;;
  esac
  # A key prompt nobody answers must not block the job forever.
  /usr/bin/codesign "${args[@]}" "$p" </dev/null &
  pid=$!
  (sleep 120 && kill "$pid" 2>/dev/null) &
  wait "$pid" || echo "$(date '+%F %T') codesign failed for $p" >&2
done
