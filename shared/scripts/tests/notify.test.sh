#!/usr/bin/env bash
# Tests for the two scripted notification seams (see shared/notify.nix):
# hosts/rpi5/scripts/telegram-alert.sh's incident lifecycle, and telegram-send.sh.
#
# Offline: a stub `curl` earlier on PATH logs one line per call (newlines folded
# to '|') and replies with a canned Bot API response, so nothing reaches
# Telegram and no real token is needed.
#
# Run:  shared/scripts/tests/notify.test.sh
set -u

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

# $BASH, not /usr/bin/env: the Nix build sandbox has no /usr/bin.
{
  printf '#!%s\n' "$BASH"
  cat <<'STUB'
# The scripts pass the bot URL as a curl config on stdin (-K -): log it after the
# argv, and keep the argv alone in ARGV_LOG to check the token never lands there.
printf '%s\n' "$*" >> "$ARGV_LOG"
cfg=; case " $* " in *" -K - "*) cfg=$(cat) ;; esac
printf '%s %s' "$*" "$cfg" | tr '\n' '|' >> "$CALL_LOG"; printf '\n' >> "$CALL_LOG"
default='{"ok":true,"result":{"message_id":'"${STUB_MESSAGE_ID:-4242}"'}}'
printf '%s\n' "${STUB_RESPONSE:-$default}"
STUB
} >"$tmp/bin/curl"
chmod +x "$tmp/bin/curl"
printf 'fake-token\n' >"$tmp/token"
printf 'not-really-a-jpeg\n' >"$tmp/pic.jpg"

export PATH="$tmp/bin:$PATH" CALL_LOG="$tmp/calls" ARGV_LOG="$tmp/argv"
export TELEGRAM_TOKEN_FILE="$tmp/token" TELEGRAM_CHAT_ID=1234567
: >"$CALL_LOG"

fails=0
ok() { printf 'ok   — %s\n' "$1"; }
bad() {
  printf 'FAIL — %s\n       %s\n' "$1" "$2"
  fails=$((fails + 1))
}
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }
sent() { tail -n 1 "$CALL_LOG"; }
has() { case "$(sent)" in *"$2"*) ok "$1" ;; *) bad "$1" "want [$2] in: $(sent)" ;; esac }
hasnt() { case "$(sent)" in *"$2"*) bad "$1" "unwanted [$2] in: $(sent)" ;; *) ok "$1" ;; esac }
nth() { sed -n "$1p" "$CALL_LOG"; }
count() { wc -l <"$CALL_LOG" | tr -d ' '; }

echo "── telegram-alert.sh: incident lifecycle ─────────────────────────────"
export ALERT_STATE_DIR="$tmp/state"
alert=$here/../../../hosts/rpi5/scripts/telegram-alert.sh
fire() { printf '%s' "$1" | bash "$alert" disk-full "🔴 Disk full"; }

fire "root 96%"
has "first firing sends" "/sendMessage"
eq "exactly one call" 1 "$(count)"
eq "message id persisted" 4242 "$(cat "$ALERT_STATE_DIR/disk-full.mid")"
has "title in the body" "text=<b>🔴 Disk full</b>"

fire "root 97%"
fire "root 98%"
case "$(nth 2)$(nth 3)" in
*editMessageText*editMessageText*) ok "still-firing ticks edit in place" ;;
*) bad "still-firing ticks edit in place" "$(nth 2) / $(nth 3)" ;;
esac
eq "counter bumped" 3 "$(cat "$ALERT_STATE_DIR/disk-full.cnt")"
has "occurrence count shown" "ongoing ×3"
has "edits the original" "message_id=4242"

fire ""
has "clearing edits" "editMessageText"
has "resolve marker sent" "✅ resolved"
if [ -e "$ALERT_STATE_DIR/disk-full.mid" ]; then
  bad "state cleared on resolve" "mid file survived"
else
  ok "state cleared on resolve"
fi

before=$(count)
fire ""
fire ""
eq "clear-while-clear is silent" "$before" "$(count)"

STUB_MESSAGE_ID=9999 fire "root 99%"
has "re-fire opens a new message" "/sendMessage"
eq "new id stored" 9999 "$(cat "$ALERT_STATE_DIR/disk-full.mid")"
eq "counter reset" 1 "$(cat "$ALERT_STATE_DIR/disk-full.cnt")"

printf 'oom' | bash "$alert" memory "🔴 OOM"
has "a second key is independent" "/sendMessage"
eq "first key untouched" 9999 "$(cat "$ALERT_STATE_DIR/disk-full.mid")"

echo
echo "── telegram-alert.sh: ALERT_PER_DAY=1 ────────────────────────────────"
dfire() { printf '%s' "$1" | ALERT_PER_DAY=1 bash "$alert" units "units failed"; }
STUB_MESSAGE_ID=500 dfire "a.service failed"
has "first incident of the day sends" "/sendMessage"
dfire ""
has "resolve edits" "✅ resolved"
eq "message kept for the day" 500 "$(cat "$ALERT_STATE_DIR/units.mid")"
before=$(count)
dfire ""
eq "clear-while-clear is silent" "$before" "$(count)"
dfire "b.service failed"
has "second incident edits, never sends" "editMessageText"
has "it edits today's message" "message_id=500"
has "day count shown" "incident 2 today"
has "new body shown" "b.service failed"
dfire "b.service failed"
has "still the second incident" "incident 2 today"
dfire ""
has "resolve counts the day" "2 incident(s) today"
printf '2000-01-01\n' >"$ALERT_STATE_DIR/units.day"
STUB_MESSAGE_ID=501 dfire "c.service failed"
has "a new day sends a new message" "/sendMessage"
eq "new day's id stored" 501 "$(cat "$ALERT_STATE_DIR/units.mid")"
eq "day count reset" 1 "$(cat "$ALERT_STATE_DIR/units.n")"

echo
echo "── telegram-send.sh: one-shot sender ─────────────────────────────────"
send=$here/../telegram-send.sh

bash "$send" "hello" >/dev/null
has "posts sendMessage" "/botfake-token/sendMessage"
has "chat id from env" "chat_id=1234567"
has "defaults to HTML" "parse_mode=HTML"
has "suppresses link preview" "disable_web_page_preview=true"
has "urlencodes the text" "text=hello"

bash "$send" --mode plain "raw <text> & more" >/dev/null
hasnt "plain omits parse_mode" "parse_mode"
has "plain keeps the body" "text=raw <text> & more"

bash "$send" --mode markdown "*bold*" >/dev/null
has "markdown maps to Markdown" "parse_mode=Markdown"

bash "$send" --chat -100999 "grouped" >/dev/null
has "explicit --chat wins" "chat_id=-100999"

printf 'line one\nline two' | bash "$send" >/dev/null
has "reads the body from stdin" "text=line one|line two"

bash "$send" --photo "$tmp/pic.jpg" "a caption" >/dev/null
has "photo posts sendPhoto" "/sendPhoto"
has "photo attached" "photo=@$tmp/pic.jpg"
has "text becomes the caption" "caption=a caption"
has "an HTML caption is not read as a file" "--form-string"

bash "$send" --location 48.8566,-2.3522 >/dev/null </dev/null
has "location posts sendLocation" "/sendLocation"
has "location latitude" "latitude=48.8566"
has "location longitude" "longitude=-2.3522"
before=$(count)
bash "$send" --location "x,y" >/dev/null 2>&1 </dev/null
eq "a malformed location never dials out" "$before" "$(count)"

case "$(bash "$send" "hi")" in
*'"message_id":4242'*) ok "prints the API response" ;;
*) bad "prints the API response" "got: $(bash "$send" "hi")" ;;
esac

before=$(count)
STUB_RESPONSE='{"ok":false,"description":"chat not found"}' bash "$send" x >/dev/null 2>&1
eq "a rejected send still exits 0" 0 $?
TELEGRAM_TOKEN_FILE=$tmp/nope bash "$send" x >/dev/null 2>&1
eq "a missing token exits 0" 0 $?
TELEGRAM_CHAT_ID='' bash "$send" x >/dev/null 2>&1
eq "a missing chat id exits 0" 0 $?
eq "neither dialled out" $((before + 1)) "$(count)"

if grep -q fake-token "$ARGV_LOG"; then
  bad "the token never reaches curl's argv" "$(grep fake-token "$ARGV_LOG" | head -1)"
else
  ok "the token never reaches curl's argv"
fi

echo
[ "$fails" -eq 0 ] && echo "all checks passed" || echo "$fails check(s) failed"
exit $((fails > 0))
