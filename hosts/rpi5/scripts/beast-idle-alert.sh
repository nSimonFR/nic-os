#!/usr/bin/env bash
# Every 4h, page if beast is UP and will not put itself to sleep. beast hibernates after
# an hour unused (hosts/beast/idle-hibernate.nix); this reads that check's verdicts to
# catch it dead, pinned by a forgotten `beast-wake --no-poweroff`, or never seeing beast
# idle. One self-updating message per incident (shared/notify.nix `alert`).
#
# Env: TELEGRAM_ALERT (injected by the module), BEAST_HOST.
: "${BEAST_HOST:=beast}"

# From the local tailscaled: no auth, no ssh, works with beast off. HostName is
# `BeAsT`, hence the case-insensitive match.
online=$(tailscale status --json 2>/dev/null |
  jq -r --arg h "$BEAST_HOST" '
      .Peer // {} | to_entries
      | map(select((.value.HostName | ascii_downcase) == ($h | ascii_downcase)
                   or (.value.DNSName | ascii_downcase | startswith(($h | ascii_downcase) + "."))))
      | if length == 0 then "unknown" else (.[0].value.Online | tostring) end' ||
  echo unknown)

body=""
add() { body="${body}$1"$'\n'; }

case $online in
false) echo "beast-idle-alert: OK — $BEAST_HOST is off" ;;
true)
  # As nsimon because that is the identity tailscale SSH authorises; the service stays
  # root to read the bot token. Line 1: now, then the last sign of life of the idle
  # clock (boot, or last-busy, which a resume also writes). Then 12 h of verdicts.
  remote=$(runuser -l nsimon -c "ssh -o BatchMode=yes -o ConnectTimeout=10 \
      -o StrictHostKeyChecking=accept-new $BEAST_HOST '
        echo \$(date +%s) \$(date -d \"\$(uptime -s)\" +%s) \$(cat /run/beast-idle-hibernate.last-busy 2>/dev/null)
        journalctl -u beast-idle-hibernate --since=-12h -o short-unix --no-pager'" 2>/dev/null || true)

  if [ -z "${remote//[[:space:]]/}" ]; then
    # Up but unreachable is still worth paging: nobody can say why it is on.
    add "• <b>up</b>, but the check failed (ssh $BEAST_HOST as nsimon)"
  else
    read -r now boot busy <<<"$(head -1 <<<"$remote")"
    verdicts=$(grep 'beast-idle-hibernate: ' <<<"$remote" || true)
    last=$(tail -1 <<<"$verdicts")
    seen=$(printf '%s\n' "$boot" "${busy:-0}" "${last%%.*}" | sort -n | tail -1)
    # In an HTML message.
    last=$(tr -d '<>&' <<<"${last#*beast-idle-hibernate: }")
    total=$(grep -c . <<<"$verdicts" || true)
    idle=$(grep -c 'beast-idle-hibernate: idle' <<<"$verdicts" || true)

    if [ $((now - seen)) -gt 1800 ]; then
      add "• idle check silent for $(((now - seen) / 60)) min: it will not sleep on its own"
    elif [ "$last" = "in use (keep-awake flag (beast-wake --no-poweroff))" ]; then
      add "• only the keep-awake flag holds it up; <code>beast-wake</code> clears it"
    elif [ "$total" -ge 66 ] && [ "$idle" -eq 0 ]; then # 12 h at one check per 10 min
      add "• never idle in 12 h: $last"
    else
      echo "beast-idle-alert: OK — $BEAST_HOST is up: ${last:-no verdict yet}"
    fi
    [ -z "$body" ] || add "• <code>ssh $BEAST_HOST 'sudo systemctl poweroff'</code>"
  fi
  ;;
*) echo "beast-idle-alert: could not determine $BEAST_HOST's state (peer not found)" >&2 ;;
esac

if [ -n "$body" ]; then
  echo "beast-idle-alert: ALERT — $BEAST_HOST will not sleep" >&2
fi
# Empty body clears any open alert; non-empty opens or updates one.
printf '%s' "$body" | "$TELEGRAM_ALERT" "beast-idle-on" "🟡 beast is on and not going to sleep"
