#!/usr/bin/env bash
# Hibernates beast once nothing has used it for BEAST_IDLE_AFTER seconds. Run by
# beast-idle-hibernate.timer every 10 min from boot (idle-hibernate.nix), so it
# holds however beast came up: WOL, the power button, a watchdog reset. hypridle
# only covers a logged-in Hyprland session; at the greeter nothing else would.
#
# Each run records the last time beast was in use in $STATE; it hibernates when
# that is older than the threshold. WOL wakes it from hibernate, session intact.
# `/run/beast-keep-awake` (beast-wake --no-poweroff) pins it up until the next boot.
set -uo pipefail
: "${BEAST_IDLE_AFTER:=3600}"
STATE=/run/beast-idle-hibernate.last-busy
NET=/run/beast-idle-hibernate.net
busy=()

[ -e /run/beast-keep-awake ] && busy+=("keep-awake flag (beast-wake --no-poweroff)")

# Real logins only (class "user": desktop or ssh, an agent working over ssh is
# using the box), never greetd's greeter, a user manager, the headless streaming
# units (PAMName=login, so a "login" session with no TTY) or the Mac's permanent
# `meet-headset-state` ssh.
meet_only() { # session id: nothing in it but sshd, meet-headset-state and its children
  ps -eo pid=,ppid=,lsession=,args= | awk -v s="$1" '
    $3 != s { next }
    / [^ ]*meet-headset-state$/ { meet[$1] = 1; found = 1; next }
    $4 ~ /^sshd/ { next }
    { parent[$1] = $2 }
    END { for (p in parent) if (!(parent[p] in meet)) exit 1; exit !found }'
}
sessions=$(loginctl list-sessions --no-legend 2>/dev/null |
  awk '$6 == "user" && $3 != "greeter" { print $1, $3, $7 }' |
  while read -r id user tty; do
    [ "$tty" = - ] && [ "$(loginctl show-session "$id" -P Service 2>/dev/null)" = login ] && continue
    meet_only "$id" || echo "$user"
  done | sort -u | tr '\n' ' ' || true)
[ -n "${sessions// /}" ] && busy+=("session(s): ${sessions% }")

# A connected Moonlight client or a running game (stream-status.nix).
if stream=$(cat /run/stream-status/status 2>/dev/null) && [ -n "$stream" ]; then
  busy+=("${stream//$'\n'/; }")
fi

# Steam Link outside a game, downloads, game transfers: average traffic since the
# last check, minus Immich ML's. beast at rest stays under 0.1 MB/s (Beszel, 2026-12-28).
bytes=0
for nic in /sys/class/net/*/device; do
  for n in rx tx; do
    bytes=$((bytes + $(cat "${nic%device}statistics/${n}_bytes" 2>/dev/null || echo 0)))
  done
done
ml=0
for n in $(systemctl show immich-machine-learning -P IPIngressBytes -P IPEgressBytes 2>/dev/null || true); do
  [[ $n =~ ^[0-9]+$ ]] && ml=$((ml + n))
done
read -r since before ml_before 2>/dev/null <"$NET" || since=
echo "$(date +%s) $bytes $ml" >"$NET"
if [ -n "$since" ] && secs=$(($(date +%s) - since)) && [ "$secs" -gt 0 ]; then
  : "${ml_before:=$ml}"
  [ "$ml" -ge "$ml_before" ] && ml=$((ml - ml_before)) # else the unit restarted, from 0
  # +15 %: the unit's count leaves out the Tailscale and Ethernet overhead.
  rate=$(((bytes - before - ml * 115 / 100) / secs / 1000))
  [ "$rate" -ge 250 ] && busy+=("network at $rate kB/s")
fi

for unit in nixos-upgrade nixos-rebuild-switch-to-configuration; do
  systemctl -q is-active "$unit" && busy+=("$unit running")
done
if builds=$(pgrep -c -f 'nixos-rebuild|nix build|nix-build|nix-store -r' 2>/dev/null) && [ "$builds" -gt 0 ]; then
  busy+=("$builds nix build(s)")
fi

# A compute app on the GPU (Immich ML and ollama unload when idle). Immich ML works in
# the background: it delays hibernation while it runs, without restarting the hour.
gpu=0 immich=
pids=$(nvidia-smi --query-compute-apps=pid --format=csv,noheader 2>/dev/null) || pids=
for pid in $pids; do
  [[ $pid =~ ^[0-9]+$ ]] || continue
  if grep -q immich-machine-learning.service "/proc/$pid/cgroup" 2>/dev/null; then
    immich=1
  else
    gpu=$((gpu + 1))
  fi
done
[ "$gpu" -gt 0 ] && busy+=("$gpu process(es) on the GPU")

# A model ollama still holds is one a client (the rpi5's gate) used within its
# keep-alive, even when it sits in RAM rather than VRAM.
if models=$(curl -fsS --max-time 5 http://127.0.0.1:11434/api/ps 2>/dev/null | jq -r '.models[].name' 2>/dev/null) &&
  [ -n "$models" ]; then
  busy+=("ollama model(s) loaded: $(tr '\n' ' ' <<<"$models")")
fi

# T3 Code threads (t3code.nix). The server knows, processes don't; if it can't
# tell, assume a thread is running rather than cut one off.
if command -v t3-live-threads >/dev/null; then
  if t3=$(t3-live-threads 2>&1); then
    [ "$t3" -gt 0 ] && busy+=("$t3 T3 thread(s) running")
  else
    busy+=("T3 thread state unknown (${t3##*$'\n'})")
  fi
fi

# Anything holding a sleep block lock (T3 takes one per turn) would make
# `systemctl hibernate` refuse anyway.
if locks=$(systemd-inhibit --list --no-legend --mode=block 2>/dev/null | grep -E '(^|[: ])sleep' || true) &&
  [ -n "$locks" ]; then
  busy+=("sleep inhibitor(s): $(awk '{ print $NF }' <<<"$locks" | sort -u | tr '\n' ' ')")
fi

now=$(date +%s)
if [ ${#busy[@]} -gt 0 ]; then
  echo "$now" >"$STATE"
  reasons=$(printf '%s; ' "${busy[@]}")
  echo "beast-idle-hibernate: in use (${reasons%; })"
  exit 0
fi

# No record yet (/run is empty after a boot): count from boot, so a beast that came up and was never used still sleeps.
last=$(cat "$STATE" 2>/dev/null || echo $((now - $(cut -d. -f1 /proc/uptime))))
idle=$((now - last))
if [ "$idle" -lt "$BEAST_IDLE_AFTER" ]; then
  echo "beast-idle-hibernate: idle for $((idle / 60)) min (threshold $((BEAST_IDLE_AFTER / 60)))"
  exit 0
fi
if [ -n "$immich" ]; then
  echo "beast-idle-hibernate: idle for $((idle / 60)) min, waiting for Immich ML"
  exit 0
fi

echo "beast-idle-hibernate: idle for $((idle / 60)) min — hibernating"
# Reset the clock first: after resume the next check must not fire at once.
echo "$now" >"$STATE"
systemctl hibernate && exit 0
echo 'beast-idle-hibernate: hibernate failed — powering off'
exec systemctl poweroff
