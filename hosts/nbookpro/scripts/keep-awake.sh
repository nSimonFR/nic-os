# shellcheck shell=bash
# Keeps the Mac awake (on the charger with the lid closed too), except on battery
# under KEEP_AWAKE_MIN_BATTERY % or without internet. Runs forever under launchd
# (keep-awake.nix).

min_battery=${KEEP_AWAKE_MIN_BATTERY:-20}
interval=${KEEP_AWAKE_INTERVAL:-60}
# Failed checks in a row before "no internet": about 5 min, so a drop doesn't count.
max_misses=${KEEP_AWAKE_MAX_MISSES:-5}

misses=0
holder=
state=

low_battery() {
  local batt pct
  batt=$(pmset -g batt 2>/dev/null) || return 1
  [[ $batt == *"'Battery Power'"* ]] || return 1
  [[ $batt =~ ([0-9]+)% ]] || return 1
  pct=${BASH_REMATCH[1]}
  ((pct < min_battery))
}

# By IP, so a DNS outage doesn't count. TLS makes a captive portal fail.
# 1.1.1.1 is left out: some networks blackhole it.
internet() {
  local url
  for url in https://1.0.0.1/cdn-cgi/trace https://8.8.8.8/ \
    'https://[2606:4700:4700::1111]/cdn-cgi/trace'; do
    curl -fsS -g -m 5 -o /dev/null "$url" 2>/dev/null && return 0
  done
  return 1
}

# -s covers a closed lid; macOS ignores it on battery.
# -w: caffeinate ends with this script, even when the script is killed.
hold() {
  [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null && return
  caffeinate -i -s -w $$ &
  holder=$!
}

release() {
  [ -n "$holder" ] || return 0
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  holder=
}

trap release EXIT
trap 'exit 0' TERM INT

while :; do
  if internet; then misses=0; else misses=$((misses + 1)); fi

  if low_battery; then
    new="sleep allowed: battery under $min_battery%"
  elif ((misses >= max_misses)); then
    new="sleep allowed: no internet"
  else
    new="awake"
  fi
  if [ "$new" = awake ]; then hold; else release; fi
  if [ "$new" != "$state" ]; then
    echo "$(date '+%F %T') $new"
    state=$new
  fi

  # In the background, so TERM is handled at once.
  sleep "$interval" &
  wait $! || true
done
