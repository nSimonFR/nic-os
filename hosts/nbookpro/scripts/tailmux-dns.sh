# shellcheck shell=bash
# tailmux-dns on|off|status|watch
#
# Switches the tailmux entry that carries the personal tailnet's DNS (blocky).
# `watch` runs every 30 s from launchd: it offers to switch it off when DNS through
# the tailnet keeps failing, and to switch it back on once the link is steady.
# It never switches on its own.

api=http://127.0.0.1:1056
entry=personal-dns
state="$HOME/Library/Application Support/tailmux-dns"
mkdir -p "$state"

# 3 failed lookups out of the last 6 checks (3 min) before asking.
window=6
fails_to_ask=3
# Steady link for 20 checks (10 min), or 4 after a network change, before asking.
steady_to_ask=20
steady_after_move=4

enabled() {
  curl -fsS -m5 "$api/status" | jq -e --arg n "$entry" \
    '.tailnets[] | select(.name == $n) | .enabled' >/dev/null
}

# Only a running entry makes tailmux answer every name (NeedsLogin, Starting: not yet).
running() {
  curl -fsS -m5 "$api/status" | jq -e --arg n "$entry" \
    '.tailnets[] | select(.name == $n) | .state == "Running"' >/dev/null
}

toggle() {
  curl -fsS -m20 -X POST -H 'X-Tailmux: 1' "$api/tailnets/$entry/$1" >/dev/null
}

gateway() {
  /sbin/route -n get default 2>/dev/null | awk '/gateway:/ {print $2}'
}

# ask <message> <yes button> <no button>: prints the button, "" if it timed out.
ask() {
  /usr/bin/osascript - "$1" "$2" "$3" <<'EOF' 2>/dev/null | sed -n 's/^button returned:\([^,]*\), gave up:false$/\1/p'
on run argv
	display dialog (item 1 of argv) with title "tailmux" buttons {item 3 of argv, item 2 of argv} default button 2 with icon caution giving up after 90
end run
EOF
}

now() { date +%s; }

snoozed() {
  [ -f "$state/snooze-until" ] && [ "$(now)" -lt "$(cat "$state/snooze-until")" ]
}

snooze() { echo $(($(now) + $1)) >"$state/snooze-until"; }

# One check while the DNS entry is on: can tailmux still answer a public name?
watch_on() {
  rm -f "$state/cut" "$state/steady"
  ok=1
  if ! /usr/bin/dig +time=2 +tries=1 +short example.com @198.18.0.53 2>/dev/null |
    grep -qE '^[0-9.]+$'; then
    # Counts only while the internet answers by IP: no offer in a dead zone.
    curl -fsS -m3 -o /dev/null https://1.0.0.1/cdn-cgi/trace 2>/dev/null && ok=0
  fi
  {
    tail -n $((window - 1)) "$state/checks" 2>/dev/null || true
    echo "$ok"
  } >"$state/checks.new"
  mv "$state/checks.new" "$state/checks"
  fails=$(grep -c '^0$' "$state/checks" || true)
  [ "$fails" -ge "$fails_to_ask" ] || return 0
  snoozed && return 0
  echo "$(date +%T) $fails/$window lookups failed, asking"
  case $(ask "Connexion instable : le DNS du tailnet (blocky) ne répond plus, donc les sites ne chargent plus. Couper le DNS tailnet ? Tes machines restent accessibles." "Couper" "Ignorer 30 min") in
  Couper)
    toggle disable
    gateway >"$state/cut"
    rm -f "$state/checks"
    echo "$(date +%T) switched off"
    ;;
  "Ignorer 30 min") snooze 1800 ;;
  *) snooze 600 ;;
  esac
}

# One check while it is off, only if we switched it off: is the link steady again?
watch_off() {
  [ -f "$state/cut" ] || return 0
  t=$(curl -fsS -m3 -o /dev/null -w '%{time_total}' \
    https://controlplane.tailscale.com/derpmap/default 2>/dev/null || echo 9)
  if awk -v t="$t" 'BEGIN {exit !(t < 1.0)}'; then
    echo $(($(cat "$state/steady" 2>/dev/null || echo 0) + 1)) >"$state/steady"
  else
    echo 0 >"$state/steady"
  fi
  steady=$(cat "$state/steady")
  need=$steady_to_ask
  [ "$(gateway)" != "$(cat "$state/cut")" ] && need=$steady_after_move
  [ "$steady" -ge "$need" ] || return 0
  echo "$(date +%T) steady for $steady checks, asking"
  case $(ask "Connexion stable à nouveau. Rallumer le DNS du tailnet (blocky) ?" "Rallumer" "Plus tard") in
  Rallumer)
    toggle enable
    rm -f "$state/cut" "$state/steady"
    echo "$(date +%T) switched on"
    ;;
  *) echo 0 >"$state/steady" ;;
  esac
}

case ${1:-status} in
on)
  toggle enable
  rm -f "$state/cut" "$state/steady" "$state/checks" "$state/snooze-until"
  ;;
off)
  toggle disable
  # Switched off by hand: no offer to switch it back on.
  rm -f "$state/cut" "$state/steady"
  ;;
status)
  if enabled; then echo "tailnet DNS: on"; else echo "tailnet DNS: off"; fi
  ;;
watch)
  if running; then
    watch_on
  elif ! enabled; then
    watch_off
  fi
  ;;
*)
  echo "usage: tailmux-dns on|off|status|watch" >&2
  exit 2
  ;;
esac
