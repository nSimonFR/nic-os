#!/usr/bin/env bash
# Usage: mac-codesign <identity> <app or binary>...
# Signs each path with <identity> unless it already carries it. TCC then keys its
# grants to the certificate instead of the build's hash, so they survive rebuilds.
# Creates the self-signed certificate in the login keychain on first run; a new
# certificate (new Mac, deleted key) means granting the permissions once more.
id=$1
shift
kc="$HOME/Library/Keychains/login.keychain-db"
log() { echo "$(date '+%F %T') $*"; }

if ! /usr/bin/security find-identity -p codesigning "$kc" | grep -qF "\"$id\""; then
  log "creating the \"$id\" certificate"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  cat >"$tmp/cfg" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$id
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
  pass=$(openssl rand -hex 12)
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/cfg" \
    -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null
  # -legacy: the Keychain can't read OpenSSL 3's default PKCS#12 encryption.
  openssl pkcs12 -export -legacy -name "$id" -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
    -out "$tmp/id.p12" -passout "pass:$pass"
  # -T: codesign uses the key without a prompt (checked 10/12).
  /usr/bin/security import "$tmp/id.p12" -k "$kc" -P "$pass" -T /usr/bin/codesign
fi

signed() {
  # Captured first: grep -q under pipefail can fail the pipeline (SIGPIPE).
  local info
  info=$(/usr/bin/codesign -dv --verbose=2 "$1" 2>&1 || true)
  grep -qF "Authority=$id" <<<"$info"
}

# WatchPaths fires while copyApps is still rewriting T3, and a codesign racing the
# copy fails ("No such file or directory", 10/12): settle first, retry on failure.
sleep 10
for p in "$@"; do
  for attempt in 1 2 3 4; do
    [ -e "$p" ] || break
    signed "$p" && break
    log "signing $p (attempt $attempt)"
    args=(--force --sign "$id")
    case $p in
    *.app) args+=(--deep) ;;
    *) args+=(--identifier "$(basename "$p")") ;;
    esac
    # A key prompt nobody answers must not block the job forever.
    /usr/bin/codesign "${args[@]}" "$p" </dev/null &
    pid=$!
    (sleep 120 && kill "$pid" 2>/dev/null) &
    wait "$pid" && signed "$p" && break
    log "codesign failed for $p" >&2
    sleep 20
  done
done
