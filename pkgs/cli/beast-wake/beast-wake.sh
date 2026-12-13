#!/usr/bin/env bash
# Wake beast (or pin it awake), then say whether it is in use. WOL is layer-2, so
# this runs on the rpi5, beast's only LAN neighbour; other hosts get a package that
# just runs it there (default.nix). beast hibernates itself after 1 h unused
# (hosts/beast/idle-hibernate.nix); WOL wakes it from hibernate or poweroff.
#
# Usage: beast-wake [--status | --no-poweroff | --cancel]
#   (none)         wake; it hibernates again after 1 h unused
#   --status       report only, never wake
#   --no-poweroff  wake and pin it up until its next boot
#   --cancel       pin it up, without waking
# Env: BEAST_MAC, BEAST_HOST, BEAST_LAN_BROADCAST, BEAST_WAIT_SECS.
: "${BEAST_MAC:=c8:7f:54:0a:40:ec}" "${BEAST_HOST:=beast}"
: "${BEAST_LAN_BROADCAST:=192.168.1.255}" "${BEAST_WAIT_SECS:=180}"

mode=${1:-wake}
case $mode in
wake | --status | --no-poweroff | --cancel) ;;
-h | --help) echo "usage: beast-wake [--status | --no-poweroff | --cancel]" && exit 0 ;;
*) echo "usage: beast-wake [--status | --no-poweroff | --cancel]" >&2 && exit 2 ;;
esac

# IdentityAgent=none: an agent forwarded from the Mac refuses to sign here, and
# ssh would give up before trying the rpi5's own key.
ssh_beast() {
  ssh -o BatchMode=yes -o IdentityAgent=none -o ConnectTimeout=8 \
    -o StrictHostKeyChecking=accept-new "$BEAST_HOST" "$@"
}

if ! ssh_beast true 2>/dev/null; then
  case $mode in --status | --cancel)
    echo "beast: unreachable (off, hibernated or wedged)" >&2
    exit 1
    ;;
  esac
  # Fire-and-forget UDP: 3× each, both broadcasts (some switches drop 255.255.255.255).
  for _ in 1 2 3; do
    wakeonlan "$BEAST_MAC" >/dev/null
    wakeonlan -i "$BEAST_LAN_BROADCAST" "$BEAST_MAC" >/dev/null
  done
  echo "beast: WOL sent, waiting for ssh (~40 s)"
  deadline=$((SECONDS + BEAST_WAIT_SECS))
  until ssh_beast true 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "beast: no ssh after ${BEAST_WAIT_SECS}s; a hard GPU stall needs a physical power-cycle" >&2
      exit 1
    fi
    sleep 5
  done
fi

# The keep-awake flag is read by idle-hibernate.sh; it dies with /run at boot.
case $mode in
--no-poweroff | --cancel) ssh_beast sudo touch /run/beast-keep-awake ;;
wake) ssh_beast sudo rm -f /run/beast-keep-awake ;;
esac

# Uptime, the flag, and the verdict of idle-hibernate.sh's last run (every 10 min).
ssh_beast bash -s <<'REMOTE'
up=$(cut -d. -f1 /proc/uptime)
echo "beast: up $((up / 3600))h$(printf %02d $((up % 3600 / 60)))"
[ -e /run/beast-keep-awake ] && echo "beast: pinned awake until next boot (a plain beast-wake unpins it)"
last=$(journalctl -u beast-idle-hibernate -o short-unix -n 30 --no-pager 2>/dev/null |
  grep -E ': (in use|idle for)' | tail -1)
if [ -n "$last" ]; then
  echo "beast: ${last#*beast-idle-hibernate: } ($((($(date +%s) - ${last%%.*}) / 60)) min ago)"
else
  echo "beast: no idle check since boot yet (runs every 10 min)"
fi
REMOTE
