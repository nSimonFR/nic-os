---
name: dawarich
description: Recap yesterday's location history and fix the timeline in Dawarich — summarize where you went, and confirm/rename/merge/decline the auto-suggested visits. Use for a daily location recap, "where did I go yesterday", or reviewing/cleaning up Dawarich visits.
homepage: https://dawarich.app
metadata: {"openclaw":{"emoji":"🗺️","requires":{"env":["DAWARICH_API_KEY"],"bins":["curl","jq"]},"primaryEnv":"DAWARICH_API_KEY"}}
---

# Dawarich Skill

Use this skill for the user's **Dawarich** self-hosted location history (a Google
Timeline alternative): a recap of a past day, and the daily job of turning Dawarich's
auto-suggested **visits** into a clean timeline (confirm / rename / merge / decline).

Dawarich runs a nightly Sidekiq job (Geoapify-backed) that detects stops and creates
**visits** with `status = "suggested"`. Your job here is to summarize the day and help
the user confirm the good ones, rename the mislabelled ones, merge duplicates, and
decline the noise.

## Setup

On this host (rpi5) call the Dawarich API at **`http://dawarich.home.arpa:13900`**, a
loopback alias routed through Agent Vault (your `HTTP_PROXY`), which swaps the
placeholder `__dawarich_api_key__` for the real key. You never hold the key.
Dawarich sleeps after 10 min idle: the first call wakes it and can take 30 s to a few
minutes, so don't give it a short `--max-time` or retry it as a failure.

```bash
export DAWARICH_BASE_URL="${DAWARICH_BASE_URL:-http://dawarich.home.arpa:13900}"   # API (via Agent Vault)
export DAWARICH_WEB_URL="${DAWARICH_WEB_URL:-https://rpi5.gate-mintaka.ts.net:3900}"  # UI (for user-facing links)
AUTH=(-H "Authorization: Bearer __dawarich_api_key__")
```

Reads go through Code Mode; the REST calls below remain only for what its tools lack
(visit ids, edits, raw points). Reuse `"${AUTH[@]}"` in each. `DAWARICH_BASE_URL` is a local alias, only
reachable from rpi5 — never put it in a message. Links you send the user must use
`DAWARICH_WEB_URL` (the Tailscale Serve URL, reachable from their phone on the tailnet).

> **Exec-guard note:** the agent's exec safety guard blocks any `$(...)` command
> substitution, so never inline `$(date …)` or `KEY=$(cat …)`. When you need a date,
> run `date -I -d yesterday` (and `date -I`) as their **own** commands first, read the
> printed value, then paste the literal date (e.g. `2026-07-19`) into the URL. Env-var
> expansion like `$DAWARICH_API_KEY` and array use like `"${AUTH[@]}"` are fine — those
> are not command substitution.

## Dawarich deep links (for user-facing messages)

The modern UI is `/map/v2` with a timeline panel that takes a date and a status filter.
Build links off `DAWARICH_WEB_URL` so they open the right day straight from Telegram:

- **Full day timeline:** `$DAWARICH_WEB_URL/map/v2?panel=timeline&date=DAY&status=all`
- **Review suggestions (the fix view):** `$DAWARICH_WEB_URL/map/v2?panel=timeline&date=DAY&status=suggested`

`DAY` is `YYYY-MM-DD` (e.g. `2026-07-19`). Always include a link to the suggestions view
in the daily message so the user can also fix the timeline visually in one tap.

## Quick connectivity check (REST only)

```bash
curl -fsS "$DAWARICH_BASE_URL/api/v1/health"        # {"status":"ok"} — no auth
curl -fsS "${AUTH[@]}" "$DAWARICH_BASE_URL/api/v1/stats" | jq '{km:.totalDistanceKm, cities:.totalCitiesVisited}'
```

If the second call 401s, the key is wrong; if it connection-refuses, the service is down.

---

## Part 1 — Daily recap (Code Mode)

Default day: yesterday (`date -I -d yesterday`, its own command). Read it with Code Mode
(`search` for `dawarich`):

```js
await codemode.dawarich_get_timeline({ start_at: "2026-07-19", end_at: "2026-07-19" })
```

It returns per day a `summary` (distance, places, time moving), and `entries`: `journey`
(mode, distance) and `visit` (name, `status`, place, city, duration). A midnight-crossing
entry reappears on the next day with `continuation_of_date`: don't count it twice.
`dawarich_search_visits({ query })` finds visits by name or place; `dawarich_get_latest_location`
gives the newest point. Visit entries carry no id: Part 2 lists them with ids.

Build a compact, Telegram-friendly recap: cities, the ordered stops with names and durations,
and the journeys. Raw point counts (tracking health) still come from REST:
`GET /api/v1/points?start_at=…&end_at=…&per_page=1000`.

## Part 2 — Fix the timeline (visits)

`status` is `suggested` (needs review), `confirmed` or `declined`. Code Mode tools:

- `dawarich_list_visits({ start_at, end_at, status? })`: visits with their **ids**, oldest first.
  Use it with `status: "suggested"` to list what needs review; keep the sort stable so a place
  the user names maps back to an id. Don't send the raw list: format it per the Telegram section.
- `dawarich_update_visit({ id, status?, name? })`: confirm, decline or rename one. Naming a
  suggested visit confirms it unless `status` is given.
- `dawarich_bulk_update_visits({ ids, status })`: confirm or decline several.
- `dawarich_merge_visits({ ids })`: merge one real stop split into pieces (cannot be undone).

Never call these without an explicit user decision: the recap is read-only.
Place suggestions (`possible_places`) and attaching a place have no tool: use
`GET $DAWARICH_BASE_URL/api/v1/visits/<id>/possible_places` and
`PATCH …/visits/<id>` with `{"place_id":…}` (REST, setup above).

---

## Sending the daily message to Telegram (rich)

When this runs as the daily job (channel `telegram`), send the recap yourself rather than
relying on Hermes' plain-text channel rendering. Use `telegram-send -m rich` — a Rich
Message, per the Message format section of SOUL.md — so the recap arrives with a real
heading and list rather than emoji standing in for structure. Token lookup is the
sender's job; the chat id is in `$TELEGRAM_CHAT_ID` (exported for the service).

The header and each place name are **links** into Dawarich (deep links from the section above) —
those links are the only navigation; do **not** attach inline-keyboard buttons. Build the message
body in a file (avoids `$(...)`), then send it with `telegram-send`, which owns the token lookup,
encoding and link-preview suppression:

```bash
# ...after writing $work/message.md ...
telegram-send -m rich --chat "$TELEGRAM_CHAT_ID" < "$work/message.md"
```

Do not hand-roll `curl https://api.telegram.org/...` — see `shared/scripts/telegram-send.sh`.
Keep `--max-time 15` on every other `curl` in the send script: the exec tool kills a command after
~60s, and a few API calls + formatting can approach that on a slow day.

### Layout — one bullet list

Print **one** list of the day's visits, sorted by start time, one bullet each:

```
• {start}–{end} · {duration} · {emoji} {name}
```

- **`emoji`** carries the status: **❓** = `suggested` (still a guess, worth a look), **✅** =
  `confirmed`. Omit `declined` visits.
- **`name`** is a **link** into that day's Dawarich timeline. Trim it to its first
  comma-segment (the venue): `Restaurant Méert, Rue de l'Espérance, 23, Roubaix` →
  `Restaurant Méert`; full detail is one tap away.
- **Humanize duration:** `230` → `3h50`, `37` → `37min`.

No count line, no reply legend, no numbers — the ❓/✅ emoji and the links say it all. Header:
human date (`date -d DAY '+%a %-d %b'`, its own command) linking to the day; then a place line
with the city and point count (`(sparse)` when tracking is thin, < ~50/day).

Body shape:

```markdown
## 🗺 [Dawarich · Sat 11 Apr](…date=DAY&status=all)

📍 **Paris, France** · 13 pts (sparse)

- 16:39–17:23 · 43min · ✅ [Maison de Victor Hugo](…date=DAY&status=all)
- 17:46–18:03 · 16min · ❓ [Place Des Vosges](…date=DAY&status=suggested)
```

Past about eight visits, fold the list into `<details><summary>Visits (n)</summary>` and leave
only the ❓ ones outside — they are the ones needing a reply.

If the day has no visits at all, send a one-liner and check the point count (don't invent stops).

> A name containing `]`, `[` or `)` breaks the link syntax — escape those, or fall back to
> `-m html` for that one send. No inline-keyboard buttons.

### Applying replies

The user acts on the ❓ items either by **tapping a name** and editing in Dawarich directly, or
by **replying in Telegram** referencing the place — e.g. `rename Place des Vosges to Vosges`,
`drop the 16min one`, `confirm Méert`, `merge Méert and Grand Café`. To resolve a reference to
a visit id, re-fetch that day's **suggested** visits (same `started_at` sort) and match by name
or time, then apply:

- confirm / keep → `update_visit` with `status: "confirmed"`
- a new name → `update_visit` with `name` (confirms it)
- drop / no → `update_visit` with `status: "declined"`
- merge → `merge_visits` with the matched ids

Default to yesterday (the last recap's day) unless the user names a date. Reply confirming
exactly what changed.

## The morning "recap + fix" loop

This is the intended daily flow (also driven by a cron job):

1. Compute DAY = yesterday.
2. Send ONE rich Telegram message (see "Sending" above): human-date header + place line, then a
   bullet list of the day's stops (`time · duration · ❓/✅ name`, names linked into Dawarich).
3. When the user replies (or edits in Dawarich), resolve the referenced place to a visit id by
   re-fetching that day's suggested visits, then apply confirm / rename / drop / merge.
4. Reply confirming exactly what changed.

Never mutate a visit without an explicit user decision — the recap is read-only;
the update, merge and bulk tools only run in response to the user's reply.

## Notes / gotchas

- **Timezone:** Dawarich stores `started_at`/`ended_at` with an offset (`+02:00` in
  `Europe/Paris`). The `[11:16]` slice above shows local wall-clock time.
- **Empty day:** if the visits list is `[]`, either nothing was tracked (check the point
  count) or the nightly suggestion job hasn't run yet — say so rather than inventing stops.
- **Scope by date always** (`start_at`/`end_at`); the visits list is otherwise unbounded
  (there are 100+ historical visits).
- Read-only endpoints also useful: `GET /api/v1/areas` (named home/work areas),
  `GET /api/v1/points` (raw GPS).
