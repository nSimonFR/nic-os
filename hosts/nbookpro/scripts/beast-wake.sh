#!/usr/bin/env bash
# beast-wake from the Mac: WOL is layer-2, so the rpi5's `beast-wake` does the work
# (hosts/rpi5/scripts/beast-wake.sh). Same flags, then reports whether beast is idle.
#
# Usage: beast-wake [--status] [--no-poweroff] [--cancel]
#   --status  report only; never wakes it. Exit 1 if beast is unreachable.
# Env: BEAST_VIA (default rpi5).
: "${BEAST_VIA:=rpi5}"
status_only=no
args=()
for a in "$@"; do
  case $a in
  --status) status_only=yes ;;
  *) args+=("$a") ;;
  esac
done

if [ "$status_only" = no ]; then
  # %q: ssh re-joins argv into one string for the remote shell.
  quoted=""
  [ ${#args[@]} -gt 0 ] && quoted=$(printf ' %q' "${args[@]}")
  # shellcheck disable=SC2029 # expanding on the client is the point
  ssh "$BEAST_VIA" "beast-wake$quoted"
  # -h, --cancel and a failed wake say all there is to say.
  case " ${args[*]} " in *" -h "* | *" --help "* | *" --cancel "*) exit 0 ;; esac
fi

# rpi5's own key reaches beast; the forwarded Mac agent can't sign from there.
# Same checks as hosts/beast/idle-hibernate.sh, read from its last run (every 10 min).
# shellcheck disable=SC2016 # runs on beast
ssh "$BEAST_VIA" "ssh -o BatchMode=yes -o IdentityAgent=none -o ConnectTimeout=8 beast 'bash -s'" <<'REMOTE' ||
up=$(cut -d. -f1 /proc/uptime)
echo "beast: up $((up / 3600))h$(printf %02d $((up % 3600 / 60)))"
if [ -e /run/beast-keep-awake ]; then
  echo "beast: keep-awake flag set, it will NOT hibernate (beast-wake plain clears it)"
fi
last=$(journalctl -u beast-idle-hibernate -o short-unix -n 30 --no-pager 2>/dev/null |
  grep -E 'beast-idle-hibernate: (in use|idle for)' | tail -1 || true)
if [ -z "$last" ]; then
  echo "beast: idle check has not run yet since boot (every 10 min)"
else
  ts=${last%%.*}
  msg=${last#*beast-idle-hibernate: }
  echo "beast: $msg ($(( ($(date +%s) - ts) / 60 )) min ago)"
fi
REMOTE
  {
    echo "beast: unreachable (off, hibernated or wedged)" >&2
    exit 1
  }
