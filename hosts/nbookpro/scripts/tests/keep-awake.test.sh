#!/usr/bin/env bash
# Tests for hosts/nbookpro/scripts/keep-awake.sh, against stub pmset, curl and caffeinate.
# shellcheck disable=SC2329 # functions called through check()
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
mkdir "$T/bin"
fail=0

# $BASH: the Nix sandbox has no /usr/bin/env.
stub() {
  { echo "#!$BASH" && cat; } >"$T/bin/$1"
  chmod +x "$T/bin/$1"
}
stub pmset <<'STUB'
cat "$T/batt"
STUB
stub curl <<'STUB'
echo x >>"$T/curls"
[ -e "$T/online" ]
STUB
# Like the real one: ends with the pid given to -w.
stub caffeinate <<'STUB'
echo "$*" >"$T/args"
echo $$ >"$T/holder"
while kill -0 "$4" 2>/dev/null; do sleep 0.05; done
STUB
export T PATH="$T/bin:$PATH"
export KEEP_AWAKE_INTERVAL=0.1 KEEP_AWAKE_MAX_MISSES=5

battery() { # source percent
  printf "Now drawing from '%s'\n -InternalBattery-0 (id=1)\t%s%%; x; 1:00 remaining present: true\n" \
    "$1" "$2" >"$T/batt.new"
  mv "$T/batt.new" "$T/batt"
}
held() { [ -s "$T/holder" ] && kill -0 "$(cat "$T/holder")" 2>/dev/null; }
free() { ! held; }
# Waits up to 10 s for the state, then checks it is stable.
becomes() {
  for _ in $(seq 100); do
    "$1" && break
    sleep 0.1
  done
  sleep 0.3
  "$1"
}
check() {
  local name=$1
  shift
  if "$@"; then echo "ok   $name"; else
    echo "FAIL $name"
    fail=1
  fi
}
start() {
  bash -euo pipefail "$here/../keep-awake.sh" >>"$T/log" 2>&1 &
  pid=$!
}
trap 'kill "$pid" 2>/dev/null; rm -rf "$T"' EXIT

battery 'Battery Power' 80
touch "$T/online"
start
check "awake by default on battery" becomes held
check "holds idle sleep, and the lid on the charger" grep -qx -- "-i -s -w $pid" "$T/args"
battery 'Battery Power' 19
check "released under 20%" becomes free
battery 'Battery Power' 20
check "awake at 20%" becomes held
battery 'Battery Power' 5
check "released at 5%" becomes free
battery 'AC Power' 5
check "awake on AC whatever the charge" becomes held
echo garbage >"$T/batt"
check "unreadable battery stays awake" becomes held

rm "$T/online"
check "released without internet" becomes free
touch "$T/online"
check "awake once internet is back" becomes held

kill -9 "$(cat "$T/holder")"
sleep 0.2
check "a dead caffeinate is replaced" becomes held
kill "$pid"
check "released when the service stops" becomes free
start
check "awake after a restart" becomes held
kill -9 "$pid"
check "released when the service is killed" becomes free

# A short drop: 2 checks (3 URLs each) fail, then it is back.
export KEEP_AWAKE_INTERVAL=0.5
start
check "awake again" becomes held
before=$(cat "$T/holder")
: >"$T/curls"
rm "$T/online"
for _ in $(seq 500); do
  [ "$(wc -l <"$T/curls")" -ge 6 ] && break
  sleep 0.02
done
check "the drop was seen" [ "$(wc -l <"$T/curls")" -ge 6 ]
touch "$T/online"
sleep 3
check "a short drop changes nothing" [ "$before" = "$(cat "$T/holder")" ]
check "still held after the drop" held

[ "$fail" = 0 ] || cat "$T/log"
exit "$fail"
