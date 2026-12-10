---
name: ryot
description: Log workouts, wishlist media, log body measurements and query the self-hosted Ryot tracker through its MCP tools (Code Mode). Use when the user wants to record a gym session/workout, add a book/film/game/show to their wishlist, log a measurement, or look up what they've tracked in Ryot.
---

# Ryot

Ryot V2 is the user's media and fitness tracker. Use Code Mode (`search` for `ryot`, then
`codemode.ryot_*`). Ryot sleeps when idle: the first call can take up to 3 minutes, don't retry
it as a failure. Humans use `https://rpi5.gate-mintaka.ts.net:3710`.

## Register a workout

1. **Read before writing.** `ryot_recent_workouts`, then `ryot_workout_sets` on the closest
   match. Reuse its exact exercise ids, exercise order and set-type convention. The current
   session always overrides historical sets, reps, weights and order: write what the user
   reported. This avoids swapping a Smith-machine or cable exercise for a plain one.
2. **Resolve ids** with `ryot_find_exercise` (prefer `logged`). Never guess a name: an unknown
   id is refused. Library ids are exact human names (`Barbell Bench Press - Medium Grip`).
3. `ryot_log_workout`: per set, only the measurements of the exercise kind (reps_and_weight:
   reps + weight kg; reps; duration s; distance_and_duration: km + s…). `set_type` is normal,
   warm_up, drop or failure; default normal only when nothing says otherwise. Use real times:
   for "this morning", end now and back-date the start by the session length. Anything but
   `kind: saved` means nothing was written.
4. Correcting a workout: `ryot_delete_workout`, then save the corrected one (ask first).
   Per-set notes are a Pro feature: use the exercise `notes` or the workout `comment`.

### Personal bests

After saving, read the sets back: each set's `pbs` lists the records it set (weight, reps,
one_rm, volume…), computed against earlier sessions only. Confirm against the same exercise's
history (`ryot_query`, excluding this workout). If a PB is verified, congratulate briefly in
French with exercise and improvement (previous → new). With no history the flag is a first
performance, a baseline, not a record. Never invent a record, compare machine variants, or call
an estimated 1RM a measured max. No verified PB: just confirm the session.

## Wishlist and measurements

- Wishlist = the `Watchlist` collection plus a `backlog` status. Already in Ryot (find it
  with `ryot_query` on `entity` by name): `ryot_wishlist_add(entity_id)`. Otherwise
  `ryot_media_search(provider, query)`, then `ryot_wishlist_add(provider, external_id)`.
  Providers: `book.openlibrary`, `book.hardcover`, `movie.tmdb`, `show.tmdb`,
  `video-game.igdb`, `anime.anilist`, `manga.anilist`, `music.spotify`, `podcast.itunes`,
  `audiobook.audible`, `visual-novel.vndb`, `comic-book.metron`. `missing-config` means the
  provider key is not set in `ryot.nix`: tell the user.
- `ryot_log_measurement(metric, value)` for Weight, Body Fat, Bmi, Muscle Mass… Nothing logs
  weigh-ins automatically since the scale bridge was removed (2026-11).

## Anything else: `ryot_query`

Read-only RyotQL (tables `entity`, `event`, `relationship`; the tool describes the grammar).
Examples: a collection's items (relationship `member-of`, joined to `entity` twice), one
item's history (`event` by `entityId`: backlog, progress, complete, dropped, on_hold, review),
recent media activity, measurement readings (`eventSchemaSlug: measurement-reading`). A 400
names the bad field; select `{type:"wildcard", tableAlias}` to see a table's fields. Max 100
rows per query, 10 queries per document.
