#!/usr/bin/env bash
# Wake beast. Runs from the rpi5 because WOL is layer-2 only and this is the only
# box on beast's LAN.
#
# beast is ON, hibernated or OFF; WOL wakes it from both. beast puts itself back
# to sleep after an hour unused (hosts/beast/idle-hibernate.nix: sessions, nix
# builds, GPU jobs, loaded ollama models, live T3 threads all count as use).
# --no-poweroff / --cancel pin it up until its next boot; a plain wake clears that.
#
# Usage: beast-wake [--no-poweroff] [--cancel]
# Env: BEAST_MAC / BEAST_HOST / BEAST_LAN_BROADCAST / BEAST_WAIT_SECS.

# Link-local id, not a credential — until now it lived only in shell history.
: "${BEAST_MAC:=c8:7f:54:0a:40:ec}"
: "${BEAST_HOST:=beast}"
: "${BEAST_LAN_BROADCAST:=192.168.1.255}"
: "${BEAST_WAIT_SECS:=180}"
arm=yes cancel=no

while [ $# -gt 0 ]; do
  case $1 in
  --after)
    echo 'beast-wake: --after is gone, beast hibernates after 1h unused on its own' >&2
    shift 2
    ;;
  --no-poweroff)
    arm=no
    shift
    ;;
  --cancel)
    cancel=yes
    shift
    ;;
  -h | --help)
    echo 'beast-wake [--no-poweroff] [--cancel]'
    exit 0
    ;;
  *)
    echo "beast-wake: unknown argument: $1" >&2
    exit 2
    ;;
  esac
done

# IdentityAgent=none: from an ssh session forwarded from the Mac, the agent
# refuses to sign and ssh gives up before trying the rpi5's own key.
ssh_beast() {
  ssh -o BatchMode=yes -o IdentityAgent=none -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new "$BEAST_HOST" "$@"
}
flag=/run/beast-keep-awake
disarm() { ssh_beast "sudo touch $flag"; }

if [ "$cancel" = yes ]; then
  ssh_beast true 2>/dev/null || {
    echo "beast-wake: $BEAST_HOST unreachable — nothing to disarm" >&2
    exit 1
  }
  disarm
  echo "beast-wake: disarmed — $BEAST_HOST stays up until its next boot (or a plain beast-wake)"
  exit 0
fi

if ssh_beast true 2>/dev/null; then
  echo "beast-wake: $BEAST_HOST is already up"
else
  # Both forms (some switches drop 255.255.255.255), 3× each: it is fire-and-forget UDP.
  for _ in 1 2 3; do
    wakeonlan "$BEAST_MAC" >/dev/null
    wakeonlan -i "$BEAST_LAN_BROADCAST" "$BEAST_MAC" >/dev/null
  done
  echo "beast-wake: packets sent to $BEAST_MAC, waiting for ssh (~40s typical)"
  deadline=$((SECONDS + BEAST_WAIT_SECS))
  until ssh_beast true 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "beast-wake: no ssh after ${BEAST_WAIT_SECS}s — a hard GPU stall needs a physical power-cycle" >&2
      exit 1
    fi
    sleep 5
  done
  echo "beast-wake: $BEAST_HOST up after ${SECONDS}s"
fi

if [ "$arm" = no ]; then
  disarm
  echo "beast-wake: --no-poweroff — $BEAST_HOST stays up until its next boot"
  exit 0
fi

ssh_beast "sudo rm -f $flag" || echo "beast-wake: could not clear $flag on $BEAST_HOST" >&2
echo "beast-wake: $BEAST_HOST hibernates on its own after 1h unused"
