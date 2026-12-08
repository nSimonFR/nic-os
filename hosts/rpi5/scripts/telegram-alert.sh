#!/usr/bin/env bash
# Send-or-update a Telegram alert.
#
# Called by an alert service on every timer tick with the *current* alert body
# on stdin (an empty body means the condition has cleared). Instead of posting
# a fresh message each tick, the first firing sends one message and remembers
# its id; subsequent ticks edit that same message in place and bump an
# occurrence counter; once the body goes empty the message is edited to
# "resolved" and the stored state is cleared, so the next incident opens a new
# message. Net effect: one self-updating message per incident, no spam.
#
# ALERT_PER_DAY=1: one message per calendar day instead. A resolve keeps the
# message, and a new incident the same day edits it again (edits are silent),
# so a flapping unit pings once a day, not once per flap.
#
# Args:  $1 = state key (unique per alert)   $2 = title (HTML, static)
# Stdin: alert body (HTML). Empty / whitespace-only means "cleared".
# Env:   TELEGRAM_TOKEN_FILE  path to the bot token
#        TELEGRAM_CHAT_ID     chat to post in
#        ALERT_STATE_DIR      dir for per-alert state files
#        ALERT_PER_DAY        1 = one message per day (see above)
#        curl, jq, date, mkdir, rm, cat must be on PATH.
set -u

key=$1
title=$2
body=$(cat)

token=$(<"$TELEGRAM_TOKEN_FILE")
now=$(date '+%H:%M')

mkdir -p "$ALERT_STATE_DIR"
mid_f="$ALERT_STATE_DIR/$key.mid"
cnt_f="$ALERT_STATE_DIR/$key.cnt"
first_f="$ALERT_STATE_DIR/$key.first"
day_f="$ALERT_STATE_DIR/$key.day" # per-day mode: the message's date
n_f="$ALERT_STATE_DIR/$key.n"     # per-day mode: incidents today
on_f="$ALERT_STATE_DIR/$key.on"   # per-day mode: since when it fires now
per_day=${ALERT_PER_DAY:-0}
today=$(date +%F)
# A new day opens a new message.
if [ "$per_day" = 1 ] && [ "$(cat "$day_f" 2>/dev/null)" != "$today" ]; then
  rm -f "$mid_f" "$cnt_f" "$first_f" "$day_f" "$n_f" "$on_f"
fi

# tg METHOD TEXT [extra curl args...]
# The URL holds the token, so it goes to curl on stdin (-K -), never in argv,
# where any user could read it with ps.
tg() {
  local method=$1 text=$2
  shift 2
  printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$token" "$method" |
    curl -sf -K - -X POST \
      -d chat_id="$TELEGRAM_CHAT_ID" \
      -d parse_mode=HTML \
      -d disable_web_page_preview=true \
      "$@" \
      --data-urlencode "text=$text"
}

if [ -n "${body//[[:space:]]/}" ]; then
  # ── Condition is firing ──────────────────────────────────────────────────
  if [ "$per_day" = 1 ] && [ -f "$mid_f" ]; then
    # Today's message exists → edit it; a fresh incident bumps the day count.
    mid=$(<"$mid_f")
    n=$(cat "$n_f" 2>/dev/null || echo 1)
    [ -f "$on_f" ] || {
      n=$((n + 1))
      printf '%s\n' "$n" >"$n_f"
      printf '%s\n' "$now" >"$on_f"
    }
    text="<b>$title</b>
$body

<i>⚠ ongoing since $(<"$on_f") · incident $n today · updated $now</i>"
    tg editMessageText "$text" -d message_id="$mid" >/dev/null || true
  elif [ -f "$mid_f" ]; then
    # Already have a live message → edit it and bump the counter.
    mid=$(<"$mid_f")
    cnt=$(($(cat "$cnt_f" 2>/dev/null || echo 1) + 1))
    first=$(cat "$first_f" 2>/dev/null || echo "$now")
    printf '%s\n' "$cnt" >"$cnt_f"
    text="<b>$title</b>
$body

<i>⚠ ongoing ×$cnt · since $first · updated $now</i>"
    tg editMessageText "$text" -d message_id="$mid" >/dev/null || true
  else
    # First firing → send a fresh message and remember its id.
    text="<b>$title</b>
$body

<i>⚠ detected $now</i>"
    resp=$(tg sendMessage "$text" || true)
    mid=$(printf '%s' "$resp" | jq -r '.result.message_id // empty')
    if [ -n "$mid" ]; then
      printf '%s\n' "$mid" >"$mid_f"
      printf '1\n' >"$cnt_f"
      printf '%s\n' "$now" >"$first_f"
      if [ "$per_day" = 1 ]; then
        printf '%s\n' "$today" >"$day_f"
        printf '1\n' >"$n_f"
        printf '%s\n' "$now" >"$on_f"
      fi
    fi
  fi
else
  # ── Condition has cleared ────────────────────────────────────────────────
  if [ "$per_day" = 1 ] && [ -f "$on_f" ]; then
    # Keep today's message for the next incident.
    n=$(cat "$n_f" 2>/dev/null || echo 1)
    text="<b>$title</b>

<i>✅ resolved $now · $n incident(s) today, first at $(cat "$first_f" 2>/dev/null || echo '?')</i>"
    tg editMessageText "$text" -d message_id="$(<"$mid_f")" >/dev/null || true
    rm -f "$on_f"
  elif [ "$per_day" != 1 ] && [ -f "$mid_f" ]; then
    mid=$(<"$mid_f")
    cnt=$(cat "$cnt_f" 2>/dev/null || echo '?')
    first=$(cat "$first_f" 2>/dev/null || echo '?')
    text="<b>$title</b>

<i>✅ resolved $now · was ongoing ×$cnt since $first</i>"
    tg editMessageText "$text" -d message_id="$mid" >/dev/null || true
    rm -f "$mid_f" "$cnt_f" "$first_f"
  fi
fi
