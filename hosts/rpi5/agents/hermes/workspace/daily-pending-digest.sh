#!/usr/bin/env bash
set -euo pipefail

PATH=/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}
WORKDIR=${WORKDIR:-/home/nsimon/.hermes/workspace}
TMPDIR=${TMPDIR:-$WORKDIR/tmp}
CHAT_ID=${TELEGRAM_CHAT_ID:-82389391}
MAX_GH=${MAX_GH:-20}
MAX_BW=${MAX_BW:-20}
# Telegram caps a message at 4096 characters; the digest goes out in one.
MAX_MERGED=${MAX_MERGED:-15}
# Renovate PRs are identified by their generated branch, not a title convention.
RENOVATE_REPO=${RENOVATE_REPO:-nSimonFR/nic-os}
RENOVATE_BRANCH_PREFIX=${RENOVATE_BRANCH_PREFIX:-renovate/}
# Keep the Claude Code title carve-out for manually opened model-access bumps.
PR_ALLOW_REPO=${PR_ALLOW_REPO:-nSimonFR/nic-os}
PR_ALLOW_TITLE=${PR_ALLOW_TITLE:-claude-code}
DRY_RUN=0
NO_MARK_READ=0
RICH=1
RICH_LAYOUT=default

usage() {
  cat <<'USAGE'
Usage: daily-pending-digest.sh [--dry-run] [--no-mark-read] [--plain] [--rich-collapsible-all]

Collects GitHub notifications (PRs excluded, except Renovate branches in
RENOVATE_REPO and claude-code bumps named by PR_ALLOW_REPO/PR_ALLOW_TITLE),
the Renovate PRs merged in the last 24 h with the units failing now,
and BlogWatcher unread articles,
formats a Telegram digest, sends it, then marks included GitHub notifications
and BlogWatcher articles as read only after successful send.

Sends via Bot API sendRichMessage with native headings/collapsible sections, per
the Message format section of SOUL.md. --plain falls back to sendMessage HTML.
--rich-collapsible-all uses collapsible GitHub and BlogWatcher sections; combine
with high MAX_GH/MAX_BW to display all items.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
  --dry-run) DRY_RUN=1 ;;
  --no-mark-read) NO_MARK_READ=1 ;;
  --rich) RICH=1 ;;
  --plain) RICH=0 ;;
  --rich-collapsible-all)
    RICH=1
    RICH_LAYOUT=collapsible-all
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "unknown arg: $1" >&2
    usage >&2
    exit 2
    ;;
  esac
  shift
done

mkdir -p "$TMPDIR"
GH_RAW="$TMPDIR/daily_pending_digest_gh_raw.json"
GH_ITEMS="$TMPDIR/daily_pending_digest_gh_items.json"
GH_INCLUDED_IDS="$TMPDIR/daily_pending_digest_included_ids.txt"
BW_RAW="$TMPDIR/daily_pending_digest_blogwatcher.out"
BW_INCLUDED_IDS="$TMPDIR/daily_pending_digest_blogwatcher_ids.txt"
MSG_TXT="$TMPDIR/daily_pending_digest_message.txt"
MSG_RICH="$TMPDIR/daily_pending_digest_message.rich.html"
RICH_JSON="$TMPDIR/daily_pending_digest_rich_message.json"
MARK_LOG="$TMPDIR/daily_pending_digest_mark_read.log"
: >"$GH_INCLUDED_IDS"
: >"$BW_INCLUDED_IDS"
: >"$MARK_LOG"

html_escape() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

one_line() {
  tr '\n' ' ' | sed 's/[[:space:]]\+/ /g; s/^ //; s/ $//'
}

telegram_token() {
  if [ -n "${TELEGRAM_BOT_TOKEN:-}" ]; then
    printf '%s' "$TELEGRAM_BOT_TOKEN"
  elif [ -n "${PICOCLAW_CHANNELS_TELEGRAM_TOKEN:-}" ]; then
    printf '%s' "$PICOCLAW_CHANNELS_TELEGRAM_TOKEN"
  elif [ -r /run/agenix/telegram-bot-token ]; then
    tr -d '\n' </run/agenix/telegram-bot-token
  else
    return 1
  fi
}

is_renovate_pr() {
  local repo="$1" subject_url="$2" pr_json
  local errors="$TMPDIR/daily_pending_digest_renovate_lookup_errors"

  [ "$repo" = "$RENOVATE_REPO" ] || return 1
  [[ $subject_url == "https://api.github.com/repos/$RENOVATE_REPO/pulls/"* ]] || return 1
  [[ ${subject_url##*/} =~ ^[0-9]+$ ]] || return 1

  if ! pr_json=$(gh api "$subject_url" 2>/dev/null); then
    printf '%s\n' "$subject_url" >>"$errors"
    return 2
  fi

  jq -e --arg prefix "$RENOVATE_BRANCH_PREFIX" \
    '.head.ref | startswith($prefix)' <<<"$pr_json" >/dev/null
}

format_github() {
  if ! command -v gh >/dev/null 2>&1; then
    printf 'GitHub notifications:\n'
    printf '• error: gh not found\n'
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1; then
    printf 'GitHub notifications:\n'
    printf '• error: jq not found\n'
    return 0
  fi

  local err="$TMPDIR/daily_pending_digest_gh.err"
  if ! gh api notifications --paginate >"$GH_RAW" 2>"$err"; then
    printf 'GitHub notifications:\n'
    printf '• error: %s\n' "$(one_line <"$err" | cut -c1-220 | html_escape)"
    return 0
  fi

  # The inbox carries hundreds of PRs, so include only Renovate's generated
  # branches in nic-os plus the existing manual Claude Code model-access carve-out.
  local renovate_errors="$TMPDIR/daily_pending_digest_renovate_lookup_errors"
  : >"$renovate_errors"
  if ! jq -s -c '.[][]' "$GH_RAW" 2>"$err" |
    while IFS= read -r notification; do
      subject_type=$(jq -r '.subject.type' <<<"$notification")
      if [ "$subject_type" != "PullRequest" ]; then
        printf '%s\n' "$notification"
        continue
      fi

      repo=$(jq -r '.repository.full_name' <<<"$notification")
      title=$(jq -r '.subject.title' <<<"$notification")
      subject_url=$(jq -r '.subject.url' <<<"$notification")
      if { [ "$repo" = "$PR_ALLOW_REPO" ] && [[ $title =~ $PR_ALLOW_TITLE ]]; } ||
        is_renovate_pr "$repo" "$subject_url"; then
        printf '%s\n' "$notification"
      fi
    done | jq -s '.' >"$GH_ITEMS" 2>"$err"; then
    printf 'GitHub notifications:\n'
    printf '• error: could not parse gh output\n'
    return 0
  fi

  local count extra
  count=$(jq 'length' "$GH_ITEMS")
  printf 'GitHub notifications:\n'
  if [ -s "$renovate_errors" ]; then
    printf '• warning: could not inspect %s PR notification(s); they remain unread\n' \
      "$(wc -l <"$renovate_errors" | tr -d ' ')"
  fi
  if [ "$count" -eq 0 ]; then
    printf '• none\n'
    return 0
  fi

  jq -r --argjson max "$MAX_GH" '.[:$max][] | .id' "$GH_ITEMS" >"$GH_INCLUDED_IDS"
  # GitHub notifications expose Release subjects as API URLs ending in a numeric
  # release ID. Resolve those to their canonical public .html_url; converting the
  # number into /releases/tag/<id> produces invalid links.
  local resolved="$TMPDIR/daily_pending_digest_gh_resolved.json"
  jq -c --argjson max "$MAX_GH" '.[:$max][]' "$GH_ITEMS" |
    while IFS= read -r notification; do
      subject_type=$(jq -r '.subject.type' <<<"$notification")
      subject_url=$(jq -r '.subject.url' <<<"$notification")
      if [ "$subject_type" = "Release" ] && [[ $subject_url =~ ^https://api.github.com/repos/.*/releases/[0-9]+$ ]]; then
        if public_url=$(gh api "$subject_url" --jq '.html_url' 2>/dev/null) && [[ $public_url =~ ^https://github.com/ ]]; then
          jq --arg url "$public_url" '.subject.url = $url' <<<"$notification"
          continue
        fi
      fi
      jq '.' <<<"$notification"
    done | jq -s '.' >"$resolved"

  jq -r '
    .[] |
    "• <a href=\"" + (.subject.url
      | sub("^https://api.github.com/repos/"; "https://github.com/")
      | sub("/issues/"; "/issues/")
      | sub("/pulls/"; "/pull/")
    ) + "\">" + .repository.full_name + "</a> " + .subject.type + ": " + .subject.title
  ' "$resolved" | html_escape | sed 's/&lt;a href=/\<a href=/; s/&quot;/"/g; s/&gt;/\>/; s#&lt;/a&gt;#</a>#'

  if [ "$count" -gt "$MAX_GH" ]; then
    extra=$((count - MAX_GH))
    printf '… +%s more\n' "$extra"
  fi
}

format_auto_merged() {
  # Renovate merges minor/patch bumps without a review (renovate.json), so the
  # digest is where they are seen: what merged in the last day, next to what is
  # failing now, to tie a breakage to the bump that shipped it.
  printf 'Auto-merged updates (24 h):\n'
  local since merged
  since=$(date -u -d '24 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  # By branch, like the notifications above: Renovate adopts PRs other
  # identities opened (RENOVATE_IGNORE_PR_AUTHOR), so the author would miss them.
  if ! merged=$(gh pr list -R "$RENOVATE_REPO" --state merged --search "merged:>=$since" --limit 200 \
    --json number,title,url,headRefName 2>/dev/null |
    jq -c --arg prefix "$RENOVATE_BRANCH_PREFIX" '[.[] | select(.headRefName | startswith($prefix))]'); then
    printf '• error: could not list merged Renovate PRs\n'
  elif [ "$(jq length <<<"$merged")" -eq 0 ]; then
    printf '• none\n'
  else
    jq -r --argjson max "$MAX_MERGED" '.[:$max][] | "• <a href=\"" + .url + "\">#" + (.number|tostring) + "</a> " + (.title | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;"))' <<<"$merged"
    local n
    n=$(jq length <<<"$merged")
    [ "$n" -le "$MAX_MERGED" ] || printf '… +%s more\n' "$((n - MAX_MERGED))"
  fi

  printf '\nFailed units on rpi5:\n'
  # Each manager on its own: one that cannot be reached is reported, and the
  # digest still goes out (set -e would stop it).
  local scope out failed="" unreachable=0
  for scope in system user; do
    if out=$(systemctl "--$scope" --failed --no-legend --plain 2>&1); then
      failed+=$(awk '{print $1}' <<<"$out")$'\n'
    else
      unreachable=1
      printf '• %s manager unreachable: %s\n' "$scope" "$(one_line <<<"$out" | cut -c1-120 | html_escape)"
    fi
  done
  failed=$(sed '/^$/d' <<<"$failed" | sort -u)
  if [ -n "$failed" ]; then
    printf '%s\n' "$failed" | html_escape | sed 's/^/• /'
  elif [ "$unreachable" -eq 0 ]; then
    printf '• none\n'
  fi
}

format_blogwatcher() {
  printf 'BlogWatcher unread articles:\n'
  if ! command -v blogwatcher >/dev/null 2>&1; then
    printf '• error: blogwatcher not found\n'
    return 0
  fi

  blogwatcher scan >/dev/null 2>"$TMPDIR/daily_pending_digest_bw_scan.err" || true
  if ! blogwatcher articles >"$BW_RAW" 2>"$TMPDIR/daily_pending_digest_bw_articles.err"; then
    printf '• error: %s\n' "$(one_line <"$TMPDIR/daily_pending_digest_bw_articles.err" | cut -c1-220 | html_escape)"
    return 0
  fi

  if [ ! -s "$BW_RAW" ] || grep -qi 'No unread articles' "$BW_RAW"; then
    printf '• none\n'
    return 0
  fi

  if jq -e . "$BW_RAW" >/dev/null 2>&1; then
    local count
    count=$(jq 'if type=="array" then length else ((.articles // .items // []) | length) end' "$BW_RAW")
    if [ "$count" -eq 0 ]; then
      printf '• none\n'
      return 0
    fi
    jq -r --argjson max "$MAX_BW" \
      '(if type=="array" then . else (.articles // .items // []) end)[:$max][] | .id // empty' \
      "$BW_RAW" >"$BW_INCLUDED_IDS"
    jq -r --argjson max "$MAX_BW" '
      (if type=="array" then . else (.articles // .items // []) end) as $items |
      $items[:$max][] |
      "• " + (.title // "(untitled)") + " — " + (.feed_title // .blog // .blog_name // .source // "") + " — " + (.url // .link // "") + " — Published: " + ((.published // .published_at // .date // "") | tostring | split("T")[0])
    ' "$BW_RAW" | html_escape
    if [ "$count" -gt "$MAX_BW" ]; then
      printf '… +%s more\n' "$((count - MAX_BW))"
    fi
  else
    # Parse current blogwatcher human output into compact bullets.
    awk -v max="$MAX_BW" -v ids="$BW_INCLUDED_IDS" '
      BEGIN { shown=0; total=0 }
      /^[[:space:]]*\[[0-9]+\]/ {
        if (title != "") emit()
        line=$0
        id=$0; sub(/^[[:space:]]*\[/, "", id); sub(/\].*/, "", id)
        sub(/^[[:space:]]*\[[0-9]+\][[:space:]]+\[[^]]+\][[:space:]]+/, "", line)
        title=line; blog=""; url=""; published=""; next
      }
      /^[[:space:]]*Blog:/ { blog=$0; sub(/^[[:space:]]*Blog:[[:space:]]*/, "", blog); next }
      /^[[:space:]]*URL:/ { url=$0; sub(/^[[:space:]]*URL:[[:space:]]*/, "", url); next }
      /^[[:space:]]*Published:/ { published=$0; sub(/^[[:space:]]*Published:[[:space:]]*/, "", published); next }
      function emit() {
        total++
        if (shown < max) {
          printf "• %s", title
          if (blog != "") printf " — %s", blog
          if (url != "") printf " — %s", url
          if (published != "") printf " — Published: %s", published
          printf "\n"
          print id > ids
          shown++
        }
        title=""; blog=""; url=""; published=""
      }
      END {
        if (title != "") emit()
        if (total == 0) print "• none"
        else if (total > max) printf "… +%d more\n", total - max
      }
    ' "$BW_RAW" | html_escape
  fi
}

build_rich_message() {
  # Convert the existing compact digest into Telegram Rich HTML. Keep links from
  # format_github intact. Layout variants stay behind explicit flags.
  awk -v layout="$RICH_LAYOUT" '''
    function emit_p_end() { if (in_p) { print "</p>"; in_p=0 } }
    function close_details() { emit_p_end(); if (in_details) { print "</details>"; in_details=0 } }
    function emit_line(line) {
      if (!in_p) { printf "<p>"; in_p=1 } else { printf "<br/>" }
      printf "%s", line
    }
    NR == 1 { print "<h3>" $0 "</h3>"; next }
    NR == 2 { print "<footer>" $0 "</footer>"; next }
    $0 == "" { emit_p_end(); next }
    $0 == "GitHub notifications:" {
      close_details()
      if (layout == "collapsible-all") { print "<details open><summary>GitHub notifications</summary>"; in_details=1 }
      else { print "<h4>GitHub notifications</h4>" }
      next
    }
    $0 == "Auto-merged updates (24 h):" || $0 == "Failed units on rpi5:" {
      close_details()
      print "<h4>" substr($0, 1, length($0) - 1) "</h4>"
      next
    }
    $0 == "BlogWatcher unread articles:" {
      close_details()
      print "<details" (layout == "collapsible-all" ? " open" : "") "><summary>BlogWatcher unread articles</summary>"
      in_details=1
      next
    }
    { emit_line($0) }
    END { close_details() }
  ''' "$MSG_TXT" >"$MSG_RICH"
}

build_message() {
  {
    printf 'Daily pending digest\n'
    printf 'Generated: %s\n\n' "$(date '+%Y-%m-%d %H:%M %Z')"
    format_github
    printf '\n'
    format_auto_merged
    printf '\n'
    format_blogwatcher
  } >"$MSG_TXT"
}

send_telegram() {
  local token
  token=$(telegram_token) || {
    echo "missing Telegram bot token" >&2
    return 1
  }
  local response="$TMPDIR/daily_pending_digest_telegram_response.json"

  if [ "$RICH" -eq 1 ]; then
    build_rich_message
    jq -n --rawfile html "$MSG_RICH" '{html: $html, skip_entity_detection: false}' >"$RICH_JSON"
    printf 'url = "https://api.telegram.org/bot%s/sendRichMessage"\n' "$token" |
      curl -fsS -K - -X POST \
        -d "chat_id=${CHAT_ID}" \
        --data-urlencode "rich_message@$RICH_JSON" \
        >"$response"
  else
    printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$token" |
      curl -fsS -K - -X POST \
        -d "chat_id=${CHAT_ID}" \
        -d parse_mode=HTML \
        --data-urlencode "text@$MSG_TXT" \
        >"$response"
  fi

  jq -e '.ok == true' "$response" >/dev/null 2>&1 || {
    echo "Telegram send failed: $(cat "$response")" >&2
    return 1
  }
}

mark_read() {
  [ "$NO_MARK_READ" -eq 0 ] || return 0

  if [ -s "$GH_INCLUDED_IDS" ] && command -v gh >/dev/null 2>&1; then
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      if gh api -X PATCH "/notifications/threads/${id}" >/dev/null 2>&1; then
        printf 'github read: %s\n' "$id" >>"$MARK_LOG"
      else
        printf 'github read failed: %s\n' "$id" >>"$MARK_LOG"
      fi
    done <"$GH_INCLUDED_IDS"
  fi

  # Only what the message showed: the rest comes back tomorrow.
  if [ -s "$BW_INCLUDED_IDS" ] && command -v blogwatcher >/dev/null 2>&1; then
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      if blogwatcher read "$id" >/dev/null 2>&1; then
        printf 'blogwatcher read: %s\n' "$id" >>"$MARK_LOG"
      else
        printf 'blogwatcher read failed: %s\n' "$id" >>"$MARK_LOG"
      fi
    done <"$BW_INCLUDED_IDS"
  fi
}

build_message
if [ "$DRY_RUN" -eq 1 ]; then
  if [ "$RICH" -eq 1 ]; then
    build_rich_message
    cat "$MSG_RICH"
  else
    cat "$MSG_TXT"
  fi
  exit 0
fi
send_telegram
mark_read
printf 'sent daily pending digest; mark-read log: %s\n' "$MARK_LOG"
