"""homepage-stats: 20 fetchers that used to run on exactly one machine.

The blast radius here is low — a bug shows a wrong number on a dashboard — so
these tests are weighted differently from the destructive units: the machinery
(cache schema, backfill, error isolation, routing) plus the fetchers whose
arithmetic has actually been wrong before, each of which carries a comment in the
source saying so:

  * wakapi's NANOSECOND durations (/3.6e12)
  * airtrail's SECOND flight durations (/3600, not /60 — that reported 7922 hours
    for 29 flights)
  * ryot's MINUTE rollup with the Steam playtime dump subtracted
  * showmycards' foil-aware EUR value, and cards = SUM(quantity) not COUNT(*)
  * gramps-web summing across every tree
"""

import dataclasses
import datetime
import io
import os
import zoneinfo
import json
import urllib.error
import time

import pytest

from conftest import FakeOpener, json_reply
from nicos_scripts.homepage import stats as hs


class FakeRun:
    """Stands in for subprocess: matches a command by substring, returns text.

    Records every argv, so a test can assert `-readonly` was passed (reading a
    service's live SQLite without it creates root-owned -wal files) or that a
    fetcher never talked to a service it should not wake.
    """

    def __init__(self, answers=None):
        self.answers = list(answers or [])  # [(substring, output)]
        self.calls = []

    def __call__(self, argv, env=None):
        self.calls.append((list(argv), env))
        joined = " ".join(argv)
        for needle, out in self.answers:
            if needle in joined:
                return out(joined) if callable(out) else out
        raise AssertionError(f"unexpected command: {joined}")

    @property
    def commands(self):
        return [" ".join(c[0]) for c in self.calls]


CFG = hs.Config(
    curl="CURL",
    sqlite="SQLITE",
    psql="PSQL",
    runuser="RUNUSER",
    beszel_db="/db/beszel",
    karakeep_db="/db/karakeep",
    vaultwarden_db="/db/vw",
    wakapi_db="/db/wakapi",
    showmycards_db="/db/smc",
    gramps_trees_glob="/db/gramps/*/sqlite.db",
)


# ── Config ────────────────────────────────────────────────────────────────────


def test_every_path_is_overridable_from_the_environment():
    # The whole point of the migration: thirteen DB paths were module constants,
    # so the file only ran on one machine.
    cfg = hs.Config.from_env(
        {
            "KARAKEEP_DB": "/tmp/k.db",
            "BESZEL_DB": "/tmp/b.db",
            "WAKAPI_DB": "/tmp/w.db",
            "VAULTWARDEN_DB": "/tmp/v.db",
            "SHOWMYCARDS_DB": "/tmp/s.db",
            "OWUI_DB": "/tmp/o.db",
            "GRAMPS_TREES_GLOB": "/tmp/g/*.db",
            "SQLITE_BIN": "/bin/sq",
            "STATE_DIRECTORY": "/tmp/state",
        }
    )
    assert cfg.karakeep_db == "/tmp/k.db"
    assert cfg.showmycards_db == "/tmp/s.db"
    assert cfg.sqlite == "/bin/sq"
    assert cfg.state_file == "/tmp/state/stats.json"


def test_the_defaults_are_still_the_live_paths():
    cfg = hs.Config.from_env({})
    assert cfg.karakeep_db == "/var/lib/karakeep/db.db"
    assert cfg.state_file == "/var/lib/homepage-stats/stats.json"
    assert cfg.refresh_interval == 86400


def test_every_published_key_has_a_fetcher_and_vice_versa():
    # These were two separate literals; a new widget could be wired into one and
    # forgotten in the other, leaving its tile permanently empty.
    assert set(hs.FETCHERS) == set(hs.Stats.KEYS)


# ── the Stats registry ────────────────────────────────────────────────────────


def test_an_error_is_recorded_beside_the_last_good_values():
    # A failed refresh must not blank a tile.
    stats = hs.Stats()
    stats.set("karakeep", {"bookmarks": 10})
    stats.error("karakeep", "sqlite3: no such table")
    assert stats.get("karakeep") == {"bookmarks": 10, "error": "sqlite3: no such table"}


def test_one_broken_service_does_not_stop_the_others():
    stats = hs.Stats()
    run = FakeRun([("beszel", "boom"), ("karakeep", "7")])

    def explode(cfg, run):
        raise RuntimeError("beszel is down")

    original = hs.FETCHERS["beszel"]
    hs.FETCHERS["beszel"] = explode
    try:
        assert hs.run_fetcher(CFG, run, stats, "beszel") is False
        assert hs.run_fetcher(CFG, run, stats, "karakeep") is True
    finally:
        hs.FETCHERS["beszel"] = original
    assert stats.get("beszel") == {"error": "beszel is down"}
    assert stats.get("karakeep")["bookmarks"] == 7


def test_a_failed_fetcher_is_logged_not_only_recorded():
    # Recording alone is invisible: the entry keeps its last good numbers, the tile
    # renders them, and the `error` beside them is read by nobody. A tile's token
    # once died at an upgrade and the journal had not one line about it.
    stats = hs.Stats()
    stats.set("paperless", {"documents": 7867})
    lines = []

    def explode(cfg, run):
        raise RuntimeError("You must sign in first")

    original = hs.FETCHERS["paperless"]
    hs.FETCHERS["paperless"] = explode
    try:
        hs.run_fetcher(CFG, FakeRun(), stats, "paperless", log=lines.append)
    finally:
        hs.FETCHERS["paperless"] = original
    assert lines == ["paperless fetch failed: You must sign in first"]
    assert stats.get("paperless") == {
        "documents": 7867,
        "error": "You must sign in first",
    }


def test_a_failed_command_does_not_echo_its_arguments():
    with pytest.raises(RuntimeError) as err:
        hs.shell_runner(["false", "-u", "nsimon:s3cret"])
    assert str(err.value) == "false exited 1"
    assert err.value.__cause__ is None and err.value.__suppress_context__


def test_a_hung_command_times_out_without_its_arguments(monkeypatch):
    monkeypatch.setattr(hs, "RUN_TIMEOUT", 0.05)
    with pytest.raises(RuntimeError) as err:
        hs.shell_runner(["sleep", "5"])
    assert str(err.value) == "sleep timed out after 0.05s"


def test_a_failed_live_fetch_is_logged(monkeypatch):
    def explode(cfg, run):
        raise ValueError("locked")

    monkeypatch.setitem(hs.FETCHERS, "memos", explode)
    monkeypatch.setattr(hs, "_live_at", {})
    lines = []
    handler = hs.make_handler(hs.Stats(), hs.Config(), None, log=lines.append)
    h = handler.__new__(handler)
    h.path, h.wfile = "/memos", io.BytesIO()
    h.send_response = h.send_header = h.end_headers = lambda *a: None
    h.do_GET()
    assert lines == ["memos fetch failed: locked"]


def test_snapshot_is_a_copy():
    stats = hs.Stats()
    stats.set("paperless", {"documents": 1})
    snap = stats.snapshot()
    snap["paperless"]["documents"] = 999
    assert stats.get("paperless") == {"documents": 1}


def test_missing_lists_only_the_empty_keys():
    stats = hs.Stats()
    stats.set("paperless", {"documents": 1})
    missing = stats.missing()
    assert "paperless" not in missing
    assert len(missing) == len(hs.Stats.KEYS) - 1


# ── cache ─────────────────────────────────────────────────────────────────────


def cfg_state(tmp_path):
    return hs.Config(state_dir=str(tmp_path))


def test_the_cache_round_trips(tmp_path):
    cfg = cfg_state(tmp_path)
    stats = hs.Stats()
    stats.set("paperless", {"documents": 384})
    hs.save_cache(cfg, stats, 1234)

    fresh = hs.Stats()
    assert hs.load_cache(cfg, fresh) == 1234
    assert fresh.get("paperless") == {"documents": 384}


def test_a_cache_from_an_older_schema_is_discarded(tmp_path):
    # Otherwise a renamed field keeps serving the old shape for up to 24h after
    # the rebuild that changed it.
    cfg = cfg_state(tmp_path)
    (tmp_path / "stats.json").write_text(
        json.dumps({"_schema": 1, "_fetched_at": 999, "paperless": {"docs": 1}})
    )
    stats = hs.Stats()
    logged = []
    assert hs.load_cache(cfg, stats, log=logged.append) == 0
    assert stats.get("paperless") == {}
    assert "refetching all" in logged[0]


def test_a_missing_cache_is_not_an_error(tmp_path):
    logged = []
    assert hs.load_cache(cfg_state(tmp_path), hs.Stats(), log=logged.append) == 0
    assert logged == []


def test_a_corrupt_cache_is_reported_and_ignored(tmp_path):
    cfg = cfg_state(tmp_path)
    (tmp_path / "stats.json").write_text("{truncated")
    logged = []
    assert hs.load_cache(cfg, hs.Stats(), log=logged.append) == 0
    assert "cache load failed" in logged[0]


def test_saving_leaves_no_temp_file_behind(tmp_path):
    cfg = cfg_state(tmp_path)
    hs.save_cache(cfg, hs.Stats(), 1)
    assert not (tmp_path / "stats.json.tmp").exists()


# ── backfill ──────────────────────────────────────────────────────────────────


def test_backfill_only_fetches_the_keys_the_cache_has_no_entry_for(tmp_path):
    # A newly added widget must not wait a full day, and the socket-activated
    # services must not be woken on every restart.
    cfg = hs.Config(
        state_dir=str(tmp_path), sqlite="SQLITE", karakeep_db="/db/karakeep"
    )
    stats = hs.Stats()
    for key in hs.Stats.KEYS:
        if key != "karakeep":
            stats.set(key, {"cached": 1})
    run = FakeRun([("karakeep", "3")])

    ts = hs.backfill_missing(cfg, run, stats, 500, log=lambda _m: None)
    assert ts == 500  # the original timestamp is preserved
    assert stats.get("karakeep")["bookmarks"] == 3
    assert all("karakeep" in c for c in run.commands)


def test_a_full_cold_cache_backfill_is_dated_now(tmp_path):
    cfg = hs.Config(state_dir=str(tmp_path))
    stats = hs.Stats()
    for key in hs.Stats.KEYS:
        stats.set(key, {"x": 1})
    # Nothing missing -> nothing fetched, timestamp untouched.
    assert hs.backfill_missing(cfg, FakeRun(), stats, 0, log=lambda _m: None) == 0


def test_the_refresh_loop_runs_every_fetcher_and_saves(tmp_path):
    cfg = hs.Config(state_dir=str(tmp_path), refresh_interval=86400)
    stats = hs.Stats()
    ran = []

    original = dict(hs.FETCHERS)
    try:
        for key in list(hs.FETCHERS):
            hs.FETCHERS[key] = (lambda k: lambda cfg, run: ran.append(k) or {"n": 1})(
                key
            )
        last = hs.refresh(
            cfg,
            FakeRun(),
            stats,
            0,
            sleep=lambda _s: None,
            once=True,
            log=lambda _m: None,
        )
    finally:
        hs.FETCHERS.clear()
        hs.FETCHERS.update(original)
    # Backfill covers all 19, then the loop refreshes all 19 again.
    assert len(ran) == 2 * len(hs.Stats.KEYS)
    assert last > 0
    assert (
        json.loads((tmp_path / "stats.json").read_text())["_schema"] == hs.STATS_SCHEMA
    )


# ── the read-only discipline ───────────────────────────────────────────────────


@pytest.mark.parametrize(
    ("fetcher", "answer"),
    [
        ("beszel", "1"),
        ("karakeep", "1"),
        ("vaultwarden", "1"),
        ("wakapi", "1"),
        ("showmycards", "1"),
    ],
)
def test_service_databases_are_read_with_readonly(fetcher, answer):
    # Without -readonly, sqlite3 creates root-owned -wal/-shm files next to a
    # database owned by the service user, which breaks the service.
    run = FakeRun([("SQLITE", answer)])
    hs.FETCHERS[fetcher](CFG, run)
    assert run.calls
    for argv, _env in run.calls:
        assert "-readonly" in argv


def test_paperless_is_read_from_postgres_not_its_api():
    run = FakeRun([("PSQL", "412|31|1873")])
    assert hs.FETCHERS["paperless"](CFG, run) == {
        "documents": 412,
        "tags": 31,
        "pages": 1873,
    }
    assert all("curl" not in c for c in run.commands)


# ── the fetchers whose arithmetic has been wrong before ───────────────────────


def test_wakapi_converts_nanoseconds_to_hours():
    one_hour_ns = str(int(3.6e12))
    run = FakeRun([("durations", one_hour_ns)])
    assert hs.fetch_wakapi(CFG, run) == {"today": 1.0, "last_30d": 1.0, "total": 1.0}


def test_wakapi_windows_read_time_as_epoch_milliseconds(tmp_path):
    # `time` is epoch ms. Comparing it with date strings silently matched nothing
    # (every SQLite integer sorts before every text), so both windows read 0.
    import sqlite3

    db = tmp_path / "wakapi.db"
    con = sqlite3.connect(db)
    con.execute("CREATE TABLE durations (time INTEGER, duration INTEGER)")
    now_ms = int(time.time() * 1000)
    hour_ns = int(3.6e12)
    con.executemany(
        "INSERT INTO durations VALUES (?, ?)",
        [(now_ms, hour_ns), (now_ms - 10 * 86400 * 1000, hour_ns), (0, hour_ns)],
    )
    con.commit()
    con.close()

    def run(argv, env=None):
        sql = argv[-1]
        c = sqlite3.connect(db)
        try:
            return str(c.execute(sql.rstrip(";")).fetchone()[0])
        finally:
            c.close()

    cfg = hs.Config(wakapi_db=str(db))
    assert hs.fetch_wakapi(cfg, run) == {"today": 1.0, "last_30d": 2.0, "total": 3.0}


def test_airtrail_treats_flight_duration_as_seconds():
    # /60 reported 7922 "hours" for 29 flights; the real total is 132.
    def answer(cmd):
        if "SUM(duration)" in cmd:
            return "475200"  # 132 h in seconds
        if "visited_country" in cmd:
            return "9"
        return "29"

    assert hs.fetch_airtrail(CFG, FakeRun([("PSQL", answer)])) == {
        "flights": 29,
        "countries": 9,
        "hours": 132,
    }


def test_ryot_reads_v2_events_and_leaves_games_out_of_hours():
    def answer(cmd):
        if "runtime" in cmd:
            return "600"  # minutes
        if "workout-completed" in cmd:
            return "12"
        return "300"

    out = hs.fetch_ryot(CFG, FakeRun([("PSQL", answer)]))
    assert out == {"seen": 300, "hours": 10, "workouts": 12}
    sql = " ".join(hs.RYOT_MEDIA_HOURS_SQL.split())
    assert "video-game" not in sql  # Steam lifetime playtime would swamp it


def test_romm_reads_postgres_and_converts_playtime_to_hours():
    def answer(cmd):
        assert "-d romm" in cmd
        if "duration_ms" in cmd:
            return "194400000"  # 54 h
        if "file_size_bytes" in cmd:
            return "18000000000"
        return "17"

    out = hs.fetch_romm(CFG, FakeRun([("PSQL", answer)]))
    assert out == {"games": 17, "hours": 54, "size": 18000000000}


def test_freereps_reports_distance_in_km_from_metres():
    # distance_walking_running is stored in METRES (units column says "m"):
    # 13960 m alongside 18545 steps is ~0.75 m a step. Passing qty through as-is
    # would have put "13960 km" on the tile.
    def answer(cmd):
        if "distance_walking_running" in cmd:
            return "210430.5"
        if "step_count" in cmd:
            return "18545"
        return "78.4"  # weight_body_mass

    out = hs.fetch_freereps(CFG, FakeRun([("PSQL", answer)]))
    assert out == {"km": 210.4, "steps": 18545, "weight": 78.4}


def test_freereps_distance_is_month_to_date_but_steps_are_yesterday():
    # Different windows because they answer different questions. A monthly total
    # is cumulative, so including a partial today is correct — it just grows.
    # A single-day figure with a partial day is misleading, and the aggregator
    # refreshes once every 86400s at an arbitrary hour, so a "today" step count
    # would be sampled mid-day and then frozen for 24 hours.
    seen = []

    def answer(cmd):
        seen.append(" ".join(cmd.split()))
        return "1"

    hs.fetch_freereps(CFG, FakeRun([("PSQL", answer)]))

    month = [c for c in seen if "distance_walking_running" in c]
    assert len(month) == 1
    assert "date_trunc('month', current_date)" in month[0]
    assert "time < current_date" not in month[0]  # today is included

    day = [c for c in seen if "step_count" in c]
    assert len(day) == 1
    assert "time >= current_date - INTERVAL '1 day'" in day[0]
    assert "time < current_date" in day[0]  # today is excluded


def test_freereps_weight_is_the_last_known_not_a_day_total():
    # Weigh-ins are sparse (146 rows over six years, newest over a month old), so
    # a "yesterday" weight would render 0 almost every day.
    seen = []

    def answer(cmd):
        seen.append(" ".join(cmd.split()))
        return "78.4"

    hs.fetch_freereps(CFG, FakeRun([("PSQL", answer)]))
    weighin = [c for c in seen if "weight_body_mass" in c]
    assert len(weighin) == 1
    assert "ORDER BY time DESC LIMIT 1" in weighin[0]
    assert "current_date" not in weighin[0]


def test_freereps_pins_the_source_on_sums_but_not_on_the_weigh_in():
    # health_metrics already carries two sources ("" and "FreeReps Backfill") and
    # FreeReps only dedups by source priority in its own query layer, so a plain
    # SUM sees every source at once and would double the step count.
    # "Most recent weight" has no such problem, and filtering it there would
    # freeze the tile on the last Apple value once a Withings sync starts writing
    # its own source — the silent-stale-tile failure mode.
    seen = []

    def answer(cmd):
        seen.append(" ".join(cmd.split()))
        return "1"

    hs.fetch_freereps(CFG, FakeRun([("PSQL", answer)]))

    sums = [c for c in seen if "SUM(qty)" in c]
    assert len(sums) == 2
    assert all("source = ''" in c for c in sums)

    weighin = [c for c in seen if "weight_body_mass" in c]
    assert len(weighin) == 1
    assert "source" not in weighin[0]


def test_freereps_never_touches_its_http_api():
    # freereps.service is socket-activated (0 MB at rest). A daily poll against
    # /api/v1/stats would wake it every day and defeat the reason it sleeps, so
    # every stat here must come from Postgres.
    run = FakeRun([("PSQL", "5")])
    hs.fetch_freereps(CFG, run)
    assert run.commands, "fetcher made no calls at all"
    for cmd in run.commands:
        assert "CURL" not in cmd
        assert "8370" not in cmd and "13348" not in cmd
        assert "PSQL" in cmd and "freereps" in cmd


def test_showmycards_counts_the_collection_not_the_catalogue():
    # `cards` is the 171k-printing Scryfall catalogue; counting it reported 171182
    # owned cards. A row in `inventories` is a stack, so cards = SUM(quantity).
    def answer(cmd):
        if "SUM(quantity)" in cmd:
            return "623"
        if "FROM lists" in cmd:
            return "5"
        return "148.87"

    run = FakeRun([("SQLITE", answer)])
    out = hs.fetch_showmycards(CFG, run)
    assert out == {"cards": 623, "decks": 5, "value": 148.87}
    # No storage_locations query at all any more: it populated a `locations` key
    # that no tile ever mapped, so the read ran daily for nothing.
    assert not [c for c in run.commands if "storage_locations" in c]


def test_the_collection_value_is_foil_aware():
    # A foil row priced from prices.eur contributes 0 whenever a printing is
    # foil-only — how an earlier naive sum came out at 125.07 instead of 148.87.
    assert "eur_foil" in hs.SHOWMYCARDS_VALUE_SQL
    assert "eur_etched" in hs.SHOWMYCARDS_VALUE_SQL


def test_gramps_web_sums_across_every_tree():
    run = FakeRun([("SQLITE", "4")])
    out = hs.fetch_gramps_web(CFG, run, find=lambda pattern: ["/db/a.db", "/db/b.db"])
    assert out == {"people": 8, "families": 8, "events": 8}


def test_gramps_web_with_no_trees_reports_zero():
    out = hs.fetch_gramps_web(CFG, FakeRun(), find=lambda pattern: [])
    assert out == {"people": 0, "families": 0, "events": 0}


def test_openknowledge_counts_markdown_outside_dot_dirs_and_assets(tmp_path):

    old = time.time() - 30 * 86400
    (tmp_path / "Cuisine").mkdir()
    (tmp_path / "Cuisine" / "a.md").write_text("x" * 10)
    (tmp_path / "b.md").write_text("y" * 5)
    os.utime(tmp_path / "b.md", (old, old))
    (tmp_path / "_assets").mkdir()
    (tmp_path / "_assets" / "img.jpg").write_bytes(b"z" * 100)
    (tmp_path / "_assets" / "stray.md").write_text("w")
    (tmp_path / ".ok").mkdir()
    (tmp_path / ".ok" / "config.md").write_text("ignored" * 100)
    out = hs.fetch_openknowledge(hs.Config(notes_dir=str(tmp_path)), None)
    assert out == {"docs": 2, "edited_7d": 1, "storage": 116}


def switch_dir(tmp_path, state, contacts):
    (tmp_path / "state.json").write_text(json.dumps(state))
    (tmp_path / "config.json").write_text(json.dumps({"timezone": "Europe/Paris"}))
    (tmp_path / "contacts.json").write_text(json.dumps({"contacts": contacts}))
    return hs.Config(switch_dir=str(tmp_path))


def test_switch_armed_shows_the_next_check_in_and_confirmed_contacts(tmp_path):
    cfg = switch_dir(
        tmp_path,
        {"armed": True, "next_due_at": 1792915200, "cycle": None},
        [{"status": "confirmed"}, {"status": "unconfirmed"}],
    )
    assert hs.fetch_switch(cfg, None, now=1792800000) == {
        "status": "armed",
        "next_due": "Sun 25/10 09:00",
        "contacts": "1/2",
    }


def test_switch_cycle_stage_wins_over_armed(tmp_path):
    for stage, status in [
        ("checkin", "overdue"),
        ("verify", "asking next of kin"),
        ("fired", "fired"),
    ]:
        cfg = switch_dir(
            tmp_path, {"armed": True, "next_due_at": 1, "cycle": {"stage": stage}}, []
        )
        assert hs.fetch_switch(cfg, None, now=0)["status"] == status


def test_switch_disarmed_has_no_due_date(tmp_path):
    cfg = switch_dir(tmp_path, {"armed": False, "next_due_at": None, "cycle": None}, [])
    assert hs.fetch_switch(cfg, None, now=0) == {
        "status": "off",
        "next_due": "-",
        "contacts": "0/0",
    }


def test_memos_counts_days_and_the_last_day_s_agenda_and_activity(tmp_path):
    text = (
        "*Escalade, puis AfterWork.*\n\n### 📅 Agenda\n\n- **Journée** Airbnb\n- **18:00** AfterWork\n\n"
        "### 🧗 Escalade - Arkose · 7 tops · 44 m\n\n- 🟢 **Vert**: 7\n\n"
        "### 🚲 Vélo - 2 trajets · 12,6 km · 40 min\n\n"
        "### 💼 Travail - 5 réunions (4h15) 19 personnes\n\n<details>\n- **09:30** Daily\n</details>"
    )
    state = {
        "2026-10-29": {"memo": "m/a", "text": text},
        "2026-10-28": {"memo": "m/b", "text": "### 📷 Photos - 3"},
        "2026-10-30": {},
        "_dispatch": {"memo": "x"},
    }
    (tmp_path / "days.json").write_text(json.dumps(state))
    cfg = hs.Config(journal_state=str(tmp_path / "days.json"))
    assert hs.fetch_memos(cfg, None) == {
        "days": 2,
        "agenda": 7,
        "activity": "🧗 7 tops · 🚲 13 km",
    }
    del state["2026-10-29"]
    (tmp_path / "days.json").write_text(json.dumps(state))
    assert hs.fetch_memos(cfg, None) == {"days": 1, "agenda": 0, "activity": "-"}


def test_a_live_key_is_fetched_on_every_request(tmp_path, monkeypatch):
    calls = []
    monkeypatch.setitem(
        hs.FETCHERS, "memos", lambda cfg, run: calls.append(1) or {"days": len(calls)}
    )
    stats = hs.Stats()
    handler = hs.make_handler(stats, hs.Config(), None)
    for _ in range(2):
        h = handler.__new__(handler)
        h.path, h.wfile = "/memos", __import__("io").BytesIO()
        h.send_response = h.send_header = h.end_headers = lambda *a: None
        h.do_GET()
    assert json.loads(h.wfile.getvalue()) == {"days": 2}


SURE_ROWS = [
    ("WITH food AS", "300.00|66.20"),
    ("accountable_type = 'Depository'", "6640.47|240.47"),
    ("e.amount > 0", "1928.56"),
    ("FROM budgets", "2500.0000"),
]


def test_sure_reports_cash_spend_and_the_month_budget():
    cfg = hs.Config(psql="PSQL", runuser="RUNUSER")
    run = FakeRun(SURE_ROWS)
    assert hs.fetch_sure(cfg, run) == {
        "cash": "€6,640 (240€)",
        "spend": "€1,929 (+571€)",
        "food": "€66 (+234€)",
    }


def test_the_cash_bracket_leaves_out_the_livret_a():
    """The Livret A is savings, and it is nearly the whole balance — EUR 6,400
    of EUR 6,716 — so the headline figure badly flatters what is spendable."""
    cfg = hs.Config(psql="PSQL", runuser="RUNUSER")
    run = FakeRun(SURE_ROWS)
    hs.fetch_sure(cfg, run)
    cash_query = next(c for c in run.commands if "accountable_type" in c)
    assert "livret" in cash_query.lower()


def test_food_spend_includes_the_categorys_children():
    """Sure budgets on '0 - Food' but books spend against Groceries etc."""
    cfg = hs.Config(psql="PSQL", runuser="RUNUSER")
    run = FakeRun(SURE_ROWS)
    hs.fetch_sure(cfg, run)
    food_query = next(c for c in run.commands if "WITH food AS" in c)
    assert "parent_id IN" in food_query
    # The category is matched by name, so its numeric prefix is load-bearing:
    # renumbering the categories in Sure silently zeroes the tile otherwise.
    assert "'0 - Food'" in food_query


def test_overspending_the_month_shows_a_negative_remainder():
    cfg = hs.Config(psql="PSQL", runuser="RUNUSER")
    run = FakeRun(
        [
            ("WITH food AS", "300.00|66.20"),
            ("accountable_type = 'Depository'", "6640.47|240.47"),
            ("e.amount > 0", "3100.00"),
            ("FROM budgets", "2500.0000"),
        ]
    )
    assert hs.fetch_sure(cfg, run)["spend"] == "€3,100 (-600€)"


def test_sure_spend_excludes_transfers_between_own_accounts():
    """funds_movement is money moving between the user's own accounts.

    Counting it put EUR 2350 of internal moves into a EUR 2500 budget, so a
    month that had really spent 1928 read as almost entirely gone.
    """
    cfg = hs.Config(psql="PSQL", runuser="RUNUSER")
    run = FakeRun(SURE_ROWS)
    hs.fetch_sure(cfg, run)
    spend_query = next(c for c in run.commands if "e.amount > 0" in c)
    assert "t.kind = 'standard'" in spend_query


def test_sure_cash_is_depositories_only():
    """Credit cards are liabilities; investment accounts are not spendable cash."""
    cfg = hs.Config(psql="PSQL", runuser="RUNUSER")
    run = FakeRun(SURE_ROWS)
    hs.fetch_sure(cfg, run)
    cash_query = next(c for c in run.commands if "accountable_type" in c)
    assert "'Depository'" in cash_query and "CreditCard" not in cash_query


def test_sure_never_wakes_the_socket_activated_app():
    """It used to call the REST API, waking Puma for ten minutes a day."""
    cfg = hs.Config(psql="PSQL", runuser="RUNUSER", curl="CURL")
    run = FakeRun(SURE_ROWS)
    hs.fetch_sure(cfg, run)
    assert all("CURL" not in c for c in run.commands)


NET_WORTH_JSON = json.dumps(
    {
        "assets": {
            "total": 380779.95,
            "breakdown": [
                {"category": "properties", "value": 338531.0},
                {"category": "investments", "value": 35608.4},
            ],
        },
        "liabilities": {"total": 314229.0},
    }
)


def wealthfolio_run(perf, basis_row="25827.35|35610.24|39316.91"):
    return FakeRun(
        [
            ("auth/login", ""),
            ("net-worth", NET_WORTH_JSON),
            ("performance/summary", perf),
            ("cost_basis_base", basis_row),
        ]
    )


def wealthfolio_cfg(tmp_path):
    env_file = tmp_path / "env"
    env_file.write_text("HOMEPAGE_VAR_WEALTHFOLIO_PASSWORD=pw\n")
    return hs.Config(
        curl="CURL",
        sqlite="SQLITE",
        env_file=str(env_file),
        wealthfolio_url="http://wf",
        state_dir=str(tmp_path),
    )


def test_wealthfolio_reports_cost_basis_as_the_money_put_in(tmp_path):
    """net_contribution is the obvious field and is flat ZERO in holdings mode."""
    run = wealthfolio_run(json.dumps({"returns": {"valueReturn": 0.02240884}}))
    assert hs.fetch_wealthfolio(wealthfolio_cfg(tmp_path), run) == {
        "net_worth": "€66,551 (35.6k€)",
        "invested": "€25,827 (+9,783€)",
        "return_30d": "2.24% (+881€)",
    }


def test_bracketed_amounts_from_10k_are_compact_so_the_tile_stays_one_line():
    assert hs.eur(10027) == "+10.0k€"
    assert hs.eur(-9999) == "-9,999€"
    assert hs.eur(36277, signed=False) == "36.3k€"


def test_a_loss_is_shown_with_a_minus_not_a_negative_inside_the_brackets(tmp_path):
    run = wealthfolio_run(
        json.dumps({"returns": {"valueReturn": -0.02}}),
        basis_row="30000.00|27500.00|39316.91",
    )
    got = hs.fetch_wealthfolio(wealthfolio_cfg(tmp_path), run)
    assert got["invested"] == "€30,000 (-2,500€)"
    assert got["return_30d"] == "-2.00% (-786€)"


def test_the_return_is_pre_formatted_to_two_places_in_percentage_points(tmp_path):
    """homepage's `percent` format divides by 100 and then Intl multiplies back,
    so it renders the raw number at zero decimals — 0.0224 showed as "0%".
    `float` keeps decimals but drops trailing zeros, so a flat 2.2% would lose a
    place. Formatting here is the only way to guarantee exactly two."""
    run = wealthfolio_run(json.dumps({"returns": {"valueReturn": 0.022}}))
    assert hs.fetch_wealthfolio(wealthfolio_cfg(tmp_path), run)[
        "return_30d"
    ].startswith("2.20%")


def test_a_negative_month_keeps_its_sign(tmp_path):
    run = wealthfolio_run(json.dumps({"returns": {"valueReturn": -0.0151}}))
    assert hs.fetch_wealthfolio(wealthfolio_cfg(tmp_path), run)[
        "return_30d"
    ].startswith("-1.51%")


def test_wealthfolio_asks_for_a_thirty_day_window(tmp_path):
    run = wealthfolio_run(json.dumps({"returns": {"valueReturn": 0.01}}))
    hs.fetch_wealthfolio(wealthfolio_cfg(tmp_path), run)
    body = next(c for c in run.commands if "performance/summary" in c)
    assert hs.days_ago(30) in body and hs.today() in body


def test_wealthfolio_reports_no_return_when_the_app_cannot_compute_one(tmp_path):
    """In HOLDINGS mode the API returns null rather than a wrong number.

    A tile field of None renders empty; inventing one from the value delta gave
    -21k for a month that returned +3.75%, because a transfer out of an account
    is indistinguishable from a loss.
    """
    run = wealthfolio_run(json.dumps({"returns": {"valueReturn": None}}))
    assert hs.fetch_wealthfolio(wealthfolio_cfg(tmp_path), run)["return_30d"] is None


def test_wealthfolio_uses_the_app_port_not_the_read_only_vhost(tmp_path):
    """:3700 is the write-refusing nginx front; /performance/summary is a POST."""
    run = wealthfolio_run(json.dumps({"returns": {"valueReturn": 0.01}}))
    hs.fetch_wealthfolio(wealthfolio_cfg(tmp_path), run)
    assert all(":3700" not in c for c in run.commands)


def test_wealthfolio_reads_its_database_read_only(tmp_path):
    """Writing -wal/-shm as root would break the wealthfolio-owned service."""
    run = wealthfolio_run(json.dumps({"returns": {"valueReturn": 0.01}}))
    hs.fetch_wealthfolio(wealthfolio_cfg(tmp_path), run)
    assert any("-readonly" in c for c in run.commands if "cost_basis_base" in c)


# The issue/PR split this file used to test is gone: both counts were
# structurally 0 on an instance whose 167 repositories are mirrors and personal
# pushes. See test_forgejo_counts_mirrors_whose_next_sync_is_in_the_past.


# ── Calino: counts over Nextcloud's CalDAV ────────────────────────────────────
#
# The bug class these guard is not arithmetic, it is asking the WRONG QUESTION:
# recurrence and local days. See the block comment above fetch_calino.

# Deliberately served under the /nextcloud webroot the live server uses
# (overwritewebroot), while the fetcher dials /remote.php/dav directly — the paths it
# queries must be rebuilt from the base, not joined from these hrefs.
CALDAV_HOME_XML = """<?xml version="1.0"?>
<d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"
               xmlns:cs="http://calendarserver.org/ns/">
  <d:response>
    <d:href>/nextcloud/remote.php/dav/calendars/nsimon/</d:href>
    <d:propstat><d:prop>
      <d:resourcetype><d:collection/></d:resourcetype>
    </d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/nextcloud/remote.php/dav/calendars/nsimon/personal/</d:href>
    <d:propstat><d:prop>
      <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
      <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
    </d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/nextcloud/remote.php/dav/calendars/nsimon/reminders/</d:href>
    <d:propstat><d:prop>
      <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
      <c:supported-calendar-component-set><c:comp name="VTODO"/></c:supported-calendar-component-set>
    </d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/nextcloud/remote.php/dav/calendars/nsimon/inbox/</d:href>
    <d:propstat><d:prop>
      <d:resourcetype><d:collection/><c:schedule-inbox/></d:resourcetype>
    </d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/nextcloud/remote.php/dav/calendars/nsimon/calino-settings/</d:href>
    <d:propstat><d:prop>
      <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
      <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
    </d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/nextcloud/remote.php/dav/calendars/nsimon/calendargooglecom-4/</d:href>
    <d:propstat><d:prop>
      <d:resourcetype><d:collection/><cs:subscribed/></d:resourcetype>
      <c:supported-calendar-component-set><c:comp name="VEVENT"/><c:comp name="VTODO"/></c:supported-calendar-component-set>
    </d:prop></d:propstat>
  </d:response>
</d:multistatus>
"""


def multistatus(hrefs):
    """A calendar-query answer. Takes a count (opaque hrefs) or explicit hrefs.

    The task count is an INTERSECTION of two answers by href, so the identities have
    to be controllable, not just the totals.
    """
    if isinstance(hrefs, int):
        hrefs = [f"/o{i}.ics" for i in range(hrefs)]
    body = "".join(
        f"<d:response><d:href>{h}</d:href>"
        f"<d:propstat><d:prop><d:getetag>&quot;{i}&quot;</d:getetag></d:prop>"
        "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        for i, h in enumerate(hrefs)
    )
    return f'<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">{body}</d:multistatus>'


def calino_cfg(tmp_path):
    env_file = tmp_path / "env"
    env_file.write_text("HOMEPAGE_VAR_NEXTCLOUD_PASSWORD=app-pw\n")
    return hs.Config(
        curl="CURL",
        env_file=str(env_file),
        nextcloud_dav_url="http://nc/remote.php/dav",
        nextcloud_user="nsimon",
    )


def calino_run(today=2, week=9, pending=None, due=None, dtstart=None, current=None):
    """FakeRun for the five query shapes.

    The task answers are HREF SETS, because "due now" is `pending ∩ (DUE ∪ DTSTART) ∩
    in-range` intersected client-side — SabreDAV will not AND a prop-filter with a
    time-range. The default fixture models one of each interesting kind:

        t1  pending, has DUE, date passed      → counts
        t2  pending, has DTSTART, date passed  → counts
        t3  pending, has DUE, future           → dropped by the time-range
        t4  pending, undated                   → dropped for having no date
        t5  completed, has DUE, date passed    → dropped by the status filter

    Needle ORDER matters: every task body contains "VTODO", so the discriminating
    needles (STATUS / DUE / DTSTART / time-range) must all precede it.
    """
    pending = (
        ["/t1.ics", "/t2.ics", "/t3.ics", "/t4.ics"] if pending is None else pending
    )
    due = ["/t1.ics", "/t3.ics", "/t5.ics"] if due is None else due
    dtstart = ["/t2.ics"] if dtstart is None else dtstart
    # Undated VTODOs match every range (RFC 4791 §9.9), so t4 is in here — which is
    # exactly why the range cannot be the only date test.
    current = (
        ["/t1.ics", "/t2.ics", "/t4.ics", "/t5.ics"] if current is None else current
    )

    def events(joined):
        # The two event queries differ only in the window's end stamp: tonight's local
        # midnight vs the one seven days on. Naming them here doubles as an assertion —
        # a fetcher that built UTC windows would match neither and KeyError out.
        return multistatus(week if 'end="20260825T220000Z"' in joined else today)

    return FakeRun(
        [
            ("propfind", CALDAV_HOME_XML),
            ("NEEDS-ACTION", multistatus(pending)),
            ('prop-filter name="DUE"', multistatus(due)),
            ('prop-filter name="DTSTART"', multistatus(dtstart)),
            # Before the bare "time-range" needle: the event bodies carry a time-range too,
            # and only the VTODO one should be answered with the href set.
            ("VEVENT", events),
            ("time-range", multistatus(current)),
        ]
    )


# A Wednesday 20:30 at UTC+2 — the hour that makes a UTC-midnight window wrong.
CEST = datetime.timezone(datetime.timedelta(hours=2))
NOW = datetime.datetime(2026, 8, 19, 20, 30, tzinfo=CEST)


def test_calino_counts_events_and_tasks_due_now(tmp_path):
    # Of the five fixture todos only t1 and t2 are pending, dated and arrived.
    cfg = calino_cfg(tmp_path)
    run = calino_run(today=2, week=9)
    assert hs.fetch_calino(cfg, run, now=NOW) == {"today": 2, "week": 9, "tasks": 2}


def test_calino_windows_are_local_days_not_utc(tmp_path):
    # 20:30 CEST is 18:30 UTC, so a naive utcnow()-based window would start at
    # 20260819T000000Z — two hours late, dropping every event between local midnight
    # and 02:00 and pulling in tomorrow's.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)

    windows = [c for c in run.commands if "VEVENT" in c]
    assert len(windows) == 2
    assert all('start="20260818T220000Z"' in c for c in windows)
    # Local midnight tonight, and local midnight seven days on.
    assert any('end="20260819T220000Z"' in c for c in windows)
    assert any('end="20260825T220000Z"' in c for c in windows)


def test_calino_never_reads_firstoccurence_from_postgres(tmp_path):
    # The trap: oc_calendarobjects.firstoccurence/lastoccurence bound the whole
    # recurrence set, so a weekly event running for years matches "today" every day of
    # those years. The count must come from a server-side time-range instead.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)
    assert not any("PSQL" in c or "firstoccurence" in c for c in run.commands)
    assert all("time-range" in c for c in run.commands if "VEVENT" in c)


def test_calino_asks_each_calendar_only_for_what_it_holds(tmp_path):
    # 6 of the 11 real calendars are iCloud task lists. A VTODO-only list must never
    # be asked for events, nor an event calendar for tasks.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)

    for cmd in run.commands:
        if "VEVENT" in cmd:
            assert "calendars/nsimon/personal/" in cmd
        if "VTODO" in cmd:
            assert "calendars/nsimon/reminders/" in cmd
    # Rebuilt from nextcloud_dav_url, NOT joined from the /nextcloud hrefs.
    assert not any("/nextcloud/remote.php" in c for c in run.commands)
    assert all("http://nc/remote.php/dav/" in c for c in run.commands)


def test_calino_skips_collections_that_are_not_calendars(tmp_path):
    # inbox/outbox/trashbin answer the same PROPFIND; querying them 404s or 403s.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)
    assert not any("/inbox/" in c for c in run.commands)


def test_calino_does_not_count_its_own_settings_calendar(tmp_path):
    # Calino syncs its settings AS a VEVENT in `calino-settings`, a calendar that is
    # indistinguishable from a diary over CalDAV — it advertises VEVENT and holds
    # exactly one object. Counting it reported "1 event today" on an empty day.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)
    assert not any("calino-settings" in c for c in run.commands)


def test_calino_skips_webcal_subscriptions(tmp_path):
    # `{calendarserver}subscribed` collections (TRUSK, Airbnb here) advertise
    # VEVENT and answer 207, but Nextcloud never exposes a subscription's contents over
    # DAV — every query returns zero objects, so they can only cost requests.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)
    assert not any("calendargooglecom" in c for c in run.commands)


def test_calino_excludes_undated_tasks(tmp_path):
    # t4 is pending and matches the time-range — undated VTODOs overlap EVERY range per
    # RFC 4791 §9.9 — but it carries neither DUE nor DTSTART, so it is not due "now" and
    # must not count. This is the whole reason the date test cannot be the time-range.
    # Live, this is what separates 5 from 55: the five shopping/gift lists are undated.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    assert hs.fetch_calino(cfg, run, now=NOW)["tasks"] == 2

    # An account of nothing but undated items must report zero, not "all of them".
    undated = calino_run(
        due=[],
        dtstart=[],
        pending=["/a.ics", "/b.ics", "/c.ics"],
        current=["/a.ics", "/b.ics", "/c.ics"],
    )
    assert hs.fetch_calino(cfg, undated, now=NOW)["tasks"] == 0


def test_calino_excludes_future_dated_tasks(tmp_path):
    # t3 is pending with a DUE date, but outside (epoch, now] — 21 of the 27 pending in
    # `Reminders` are like this. A tile that counts them is not actionable.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)
    ranges = [c for c in run.commands if "time-range" in c and "VTODO" in c]
    assert ranges, "the future filter must be a server-side time-range"
    assert all('end="20260819T183000Z"' in c for c in ranges)  # 20:30 CEST == 18:30 UTC


def test_calino_counts_only_pending_tasks(tmp_path):
    # t5 is dated and arrived but COMPLETED. Filtered by STATUS server-side.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)
    assert any("NEEDS-ACTION" in c for c in run.commands)
    assert not any("COMPLETED" in c for c in run.commands)


def test_calino_does_not_ask_the_server_to_and_a_propfilter_with_a_time_range(tmp_path):
    # THE bug this guards. SabreDAV drops the prop-filter when a time-range shares the
    # comp-filter, and answers the range alone: `Reminders` returned 792 (every
    # completed task in range) for a query meant to yield 27. So no VTODO query may
    # carry both, and the AND has to be the href intersection.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)
    for cmd in run.commands:
        if "VTODO" in cmd and "time-range" in cmd:
            assert "prop-filter" not in cmd


def test_calino_skips_the_date_queries_when_nothing_is_pending(tmp_path):
    # Short-circuit: an all-done list costs one request, not four.
    cfg = calino_cfg(tmp_path)
    run = calino_run(pending=[])
    assert hs.fetch_calino(cfg, run, now=NOW)["tasks"] == 0
    assert not any("time-range" in c and "VTODO" in c for c in run.commands)
    assert not any("prop-filter" in c and "DUE" in c for c in run.commands)


def test_calino_skips_the_time_range_when_nothing_is_dated(tmp_path):
    # Five of the six live lists are entirely undated, so this is the common path.
    cfg = calino_cfg(tmp_path)
    run = calino_run(due=[], dtstart=[])
    assert hs.fetch_calino(cfg, run, now=NOW)["tasks"] == 0
    assert not any("time-range" in c and "VTODO" in c for c in run.commands)


def test_calino_reuses_the_nextcloud_app_password(tmp_path):
    # No second secret: serverinfo consumes this value as an NC-Token, but it is a real
    # app password, so it authenticates DAV too.
    cfg = calino_cfg(tmp_path)
    run = calino_run()
    hs.fetch_calino(cfg, run, now=NOW)
    assert all("nsimon:app-pw" in c for c in run.commands)


def ha_cfg(tmp_path):
    env_file = tmp_path / "env"
    env_file.write_text("HOMEPAGE_VAR_HA_TOKEN=t\n")
    return hs.Config(
        curl="CURL",
        sqlite="SQLITE",
        env_file=str(env_file),
        hass_url="http://ha",
        hass_db="/db/hass",
    )


HA_STATES = json.dumps(
    [
        # Voltalis: a running daily counter per room, plus the heater's own switch.
        {"entity_id": "sensor.bathroom_sdb_daily_consumption", "state": "820"},
        {"entity_id": "sensor.kitchen_cuisine_daily_consumption", "state": "480"},
        {"entity_id": "switch.living_room_salon_device_switch", "state": "on"},
        {"entity_id": "switch.bedroom_chambre_device_switch", "state": "off"},
        # Not a heater switch — must not be counted as a room.
        {"entity_id": "switch.quicksettings_athome", "state": "on"},
    ]
)


def ha_run(day="3073|3895.43", cost="16.96|0.6523|0.91125", states=HA_STATES):
    # The two statistics queries differ only by the unit they filter on.
    return FakeRun([("'Wh'", day), ("'€'", cost), ("api/states", states)])


def test_home_assistant_reports_energy_against_a_baseline(tmp_path):
    # 3073 Wh against a 3895 Wh weekly mean is -21%; 0.6523 EUR/day against
    # 0.91125 is -28%. The euro figure shown is the 30-day TOTAL, but the delta
    # beside it compares daily means — see pct_delta.
    assert hs.fetch_homeassistant(ha_cfg(tmp_path), ha_run()) == {
        "day": "3.1 kWh (-21%)",
        "cost": "€16.96 (-28%)",
        "heating": "1.3 kWh (1 on)",
    }


def test_home_assistant_reads_the_recorder_database_read_only(tmp_path):
    # Without -readonly, sqlite3 creates root-owned -wal/-shm files next to a
    # database that hass (not root) has open for writing.
    run = ha_run()
    hs.fetch_homeassistant(ha_cfg(tmp_path), run)
    sqlite_calls = [c for c in run.commands if c.startswith("SQLITE")]
    assert len(sqlite_calls) == 2
    assert all("-readonly /db/hass" in c for c in sqlite_calls)


def test_home_assistant_survives_voltalis_reporting_nothing(tmp_path):
    # Every daily counter is "unknown" for a while after an HA restart, and
    # "unavailable" between polls. Neither is a number; neither may raise.
    states = json.dumps(
        [
            {"entity_id": "sensor.bathroom_sdb_daily_consumption", "state": "unknown"},
            {
                "entity_id": "sensor.kitchen_cuisine_daily_consumption",
                "state": "unavailable",
            },
            {"entity_id": "sensor.bedroom_chambre_daily_consumption", "state": None},
        ]
    )
    out = hs.fetch_homeassistant(ha_cfg(tmp_path), ha_run(states=states))
    assert out["heating"] == "0 Wh (0 on)"


def test_home_assistant_admits_when_there_is_nothing_to_compare_against(tmp_path):
    # A fresh ha-linky backfill has no prior week and no prior month. "+100%"
    # against a zero baseline would read as a real measurement.
    out = hs.fetch_homeassistant(
        ha_cfg(tmp_path), ha_run(day="900|0", cost="4.2|0.6|0")
    )
    assert out["day"] == "900 Wh (—)"
    assert out["cost"] == "€4.20 (—)"


def test_home_assistant_tolerates_an_empty_statistics_table(tmp_path):
    # sqlite3 prints nothing at all for a query over no rows in some shapes;
    # the COALESCEs should prevent it, but the parse must not depend on that.
    out = hs.fetch_homeassistant(ha_cfg(tmp_path), ha_run(day="", cost=""))
    assert out["day"] == "0 Wh (—)"


@pytest.mark.parametrize(
    "wh,expected",
    [
        (0, "0 Wh"),
        (5, "5 Wh"),
        (999, "999 Wh"),
        (1000, "1.0 kWh"),
        (12400, "12.4 kWh"),
    ],
)
def test_watt_hours_switches_unit_at_a_kilowatt_hour(wh, expected):
    assert hs.watt_hours(wh) == expected


def recorder_db(path):
    """A recorder database with 40 complete days of hourly ha-linky statistics.

    Only the columns the two queries touch — this stands in for sqlite3(1), not
    for Home Assistant's schema, which has many more.

    Hours are built from LOCAL naive datetimes so they land in the local day the
    queries group by. A spring-forward day yields 23 of them rather than 24,
    which is exactly why the queries say `HAVING COUNT(*) >= 23`.
    """
    import sqlite3

    con = sqlite3.connect(path)
    con.executescript("""
        CREATE TABLE statistics_meta (
            id INTEGER PRIMARY KEY, statistic_id TEXT, unit_of_measurement TEXT);
        CREATE TABLE statistics (
            metadata_id INTEGER, start_ts REAL, state REAL, sum REAL);
        INSERT INTO statistics_meta VALUES
            (1, 'linky:1234', 'Wh'), (2, 'linky:1234_cost', '€');
    """)
    today = datetime.date.today()
    rows = []
    for ago in range(2, 42):
        day = today - datetime.timedelta(days=ago)
        # Newest complete day is a quiet one; the seven before it are twice that.
        wh = 100 if ago == 2 else 200
        # Halves at the 30-day boundary, so the rolling comparison is -50%.
        eur = 0.01 if ago < 30 else 0.02
        for hour in range(24):
            ts = datetime.datetime.combine(day, datetime.time(hour)).timestamp()
            rows.append((1, ts, wh, 0))
            rows.append((2, ts, eur, 0))
    con.executemany("INSERT INTO statistics VALUES (?,?,?,?)", rows)
    con.commit()
    con.close()


def real_sql_run(db_path, states=HA_STATES):
    """A `run` that executes the fetcher's SQL for real, in SQLite.

    FakeRun matches a query by substring and never parses it, so a malformed one
    passes every mocked test and fails only on the machine — which is how
    LINKY_COST_SQL shipped a CTE whose SELECT had no FROM clause.
    """
    import sqlite3

    def run(argv, env=None):
        if "api/states" in " ".join(argv):
            return states
        with sqlite3.connect(db_path) as con:
            return str(con.execute(argv[-1]).fetchone()[0])

    return run


def test_the_home_assistant_queries_are_valid_sql_over_a_real_table(tmp_path):
    db = tmp_path / "hass.db"
    recorder_db(db)
    out = hs.fetch_homeassistant(ha_cfg(tmp_path), real_sql_run(db))
    # 2400 Wh against a 4800 Wh weekly mean; 28 reported days at €0.24 against a
    # prior window at €0.48/day. Both halves come out of SQLite, not a fixture.
    assert out["day"] == "2.4 kWh (-50%)"
    assert out["cost"] == "€6.72 (-50%)"


def test_the_home_assistant_queries_ignore_incomplete_days(tmp_path):
    # Today and yesterday are always partial — Enedis publishes ~2 days behind —
    # so a half-reported day must never become "consumption halved".
    db = tmp_path / "hass.db"
    recorder_db(db)
    import sqlite3

    con = sqlite3.connect(db)
    today = datetime.date.today()
    for hour in range(3):
        ts = datetime.datetime.combine(today, datetime.time(hour)).timestamp()
        con.execute("INSERT INTO statistics VALUES (1,?,5,0)", (ts,))
    con.commit()
    con.close()
    # Unchanged: the three-hour stub is not a day.
    assert (
        hs.fetch_homeassistant(ha_cfg(tmp_path), real_sql_run(db))["day"]
        == "2.4 kWh (-50%)"
    )


def test_reactive_resume_passes_its_password_through_the_environment(tmp_path):
    pw = tmp_path / "pw"
    pw.write_text("s3cret\n")
    cfg = hs.Config(psql="PSQL", rxresume_pw_file=str(pw))
    run = FakeRun([("PSQL", "4")])
    assert hs.fetch_reactive_resume(cfg, run) == {
        "resumes": 4,
        "updated": 4,
        "public": 4,
    }
    # In the env, never on the command line.
    for argv, env in run.calls:
        assert env["PGPASSWORD"] == "s3cret"
        assert "s3cret" not in " ".join(argv)


# ── env file ──────────────────────────────────────────────────────────────────


def test_a_secret_is_read_from_the_shared_env_file(tmp_path):
    env_file = tmp_path / "env"
    env_file.write_text("HOMEPAGE_VAR_SURE_KEY=abc123\nHOMEPAGE_VAR_HA_TOKEN=xyz\n")
    cfg = hs.Config(env_file=str(env_file))
    assert hs.env_var(cfg, "SURE_KEY") == "abc123"
    with pytest.raises(KeyError):
        hs.env_var(cfg, "NOPE")


# ── routing ───────────────────────────────────────────────────────────────────


def test_every_tile_has_its_own_endpoint_and_the_root_serves_everything():
    # Routing off the stats object means adding a widget touches one place.
    stats = hs.Stats()
    stats.set("paperless", {"documents": 384})
    assert "paperless" in stats
    assert "nope" not in stats
    assert stats.get("paperless") == {"documents": 384}
    assert set(stats.snapshot()) == set(hs.Stats.KEYS)


def test_deleted_accounts_are_excluded_from_the_valuation_sums(tmp_path):
    """Deleting an account in Wealthfolio does NOT cascade to
    daily_account_valuation — 19 removed accounts left 6163 rows behind, worth
    EUR 23,626 of phantom investment value on every historical date. A bare
    sum read 57,850 where the truth was 34,224."""
    run = wealthfolio_run(json.dumps({"returns": {"valueReturn": 0.01}}))
    hs.fetch_wealthfolio(wealthfolio_cfg(tmp_path), run)
    query = next(c for c in run.commands if "cost_basis_base" in c)
    assert query.count("EXISTS (SELECT 1 FROM accounts") >= 2


def test_an_overspent_food_envelope_reads_negative():
    cfg = hs.Config(psql="PSQL", runuser="RUNUSER")
    run = FakeRun(
        [
            ("WITH food AS", "300.00|412.40"),
            ("accountable_type = 'Depository'", "6640.47|240.47"),
            ("e.amount > 0", "1928.56"),
            ("FROM budgets", "2500.0000"),
        ]
    )
    assert hs.fetch_sure(cfg, run)["food"] == "€412 (-112€)"


def test_a_key_holding_only_an_error_counts_as_missing():
    """An errored tile used to freeze for 24h: the error dict is truthy, so
    backfill skipped it and the daily tick was the next attempt."""
    stats = hs.Stats()
    stats.error("wealthfolio", "connection refused")
    assert "wealthfolio" in stats.missing()


def test_an_error_beside_good_values_does_not_count_as_missing():
    """The last-good-values behaviour must survive — a tile with data and a
    stale error still renders its data, and refetching it every loop would
    hammer a service that is merely flaky."""
    stats = hs.Stats()
    stats.set("wealthfolio", {"net_worth": "€1"})
    stats.error("wealthfolio", "transient")
    assert "wealthfolio" not in stats.missing()


def test_a_key_still_empty_after_backfill_is_retried_not_left_for_a_day(tmp_path):
    """The recurring case: a rebuild restarts homepage-stats and the service it
    reads together, the fetch loses the race, and the tile shows an error for
    24h. The loser of that race is up seconds later."""
    stats = hs.Stats()
    for key in hs.Stats.KEYS:
        stats.set(key, {"ok": 1})
    stats.error("wealthfolio", "connection refused")
    stats._data["wealthfolio"] = {"error": "connection refused"}

    attempts, slept = [], []

    def fake_fetcher(cfg, run, stats_, key, log=None):
        attempts.append(key)
        if len(attempts) == 1:  # loses the race, as on a rebuild
            stats_.error(key, "connection refused")
            return False
        stats_.set(key, {"net_worth": "€1"})  # up seconds later
        return True

    orig = hs.run_fetcher
    hs.run_fetcher = fake_fetcher
    try:
        hs.refresh(
            hs.Config(state_dir=str(tmp_path)),
            None,
            stats,
            time.time(),
            sleep=slept.append,
            once=True,
            log=lambda m: None,
        )
    finally:
        hs.run_fetcher = orig
    assert "wealthfolio" in attempts
    assert hs.RETRY_INTERVAL in slept


# ── the retired constants ─────────────────────────────────────────────────────
#
# Schema 14 removed ten fields that could not carry information: six fixed by
# construction (nextcloud users/shares, vaultwarden users, affine workspaces,
# beszel systems, reactiveresume users) and four structurally zero (forgejo
# issues/pulls, karakeep favorites, reactiveresume views). The point of these
# tests is that they do not come back — a "restore the old field" patch is easy
# to write and the numbers still render, so nothing else would catch it.

RETIRED = {
    "nextcloud": {"users", "shares"},
    "vaultwarden": {"users"},
    "beszel": {"systems"},
    "karakeep": {"favorites"},
    "forgejo": {"issues", "pulls"},
    "reactiveresume": {"users", "views"},
    # Never rendered by any tile, so the query ran daily for nothing.
    "showmycards": {"locations"},
}


def test_beszel_peak_temperature_reads_the_ten_minute_rollup():
    # Beszel keeps only ~1h of '1m' samples before rolling them up, so a 24h
    # window over '1m' silently becomes a 1h window.
    def answer(cmd):
        return "61.2" if "cpu_thermal" in cmd else "1"

    run = FakeRun([("SQLITE", answer)])
    out = hs.fetch_beszel(CFG, run)
    temp_sql = [c for c in run.commands if "cpu_thermal" in c][0]
    assert "type = '10m'" in temp_sql
    assert "'-1 day'" in temp_sql
    # By sensor NAME: rp1_adc is the I/O controller and tracks the SoC closely,
    # so taking the object's max would report "hottest sensor", not "hottest CPU".
    assert "$.t.cpu_thermal" in temp_sql
    assert out["peak_temp"] == 61.2
    assert "systems" not in out


def test_nextcloud_storage_counts_the_user_home_and_not_appdata():
    # Three storages exist; only home:: is the user's data. Summing all of them
    # folds ~1.4 MB of appdata in and drifts the day another mount appears.
    run = FakeRun(
        [
            (
                "CURL",
                json.dumps(
                    {
                        "ocs": {
                            "data": {
                                "activeUsers": {"last24hours": 1},
                                "nextcloud": {
                                    "storage": {"num_files": 2556},
                                    "shares": {"num_shares": 0},
                                },
                            }
                        }
                    }
                ),
            ),
            ("oc_cards", "249"),
            ("oc_filecache", "7556451690"),
        ]
    )
    # env_var reads the NC-Token out of the shared env file.
    cfg = hs.Config(
        curl="CURL", psql="PSQL", runuser="RUNUSER", env_file=str(_write_env())
    )
    out = hs.fetch_nextcloud(cfg, run)
    assert out == {"files": 2556, "contacts": 249, "storage": 7556451690}
    storage_sql = [c for c in run.commands if "oc_filecache" in c][0]
    assert "home::" in storage_sql
    assert "f.path = ''" in storage_sql


def _write_env():
    import pathlib
    import tempfile

    p = pathlib.Path(tempfile.mkdtemp()) / "env"
    p.write_text("HOMEPAGE_VAR_NEXTCLOUD_PASSWORD=tok\n")
    return p


def test_forgejo_counts_mirrors_not_synced_in_two_days():
    # Not "past next_update_unix": with an 8 h interval and one nightly sync,
    # that read ~20 every afternoon on a healthy instance.
    run = FakeRun(
        [
            ("COUNT(*) FROM repository;", "167"),
            ("FROM mirror", "68"),
            ("SUM(size)", "2308263025"),
        ]
    )
    out = hs.fetch_forgejo(CFG, run)
    assert out == {"repositories": 167, "stale_mirrors": 68, "size": 2308263025}
    mirror_sql = [c for c in run.commands if "FROM mirror" in c][0]
    assert "updated_unix <" in mirror_sql
    assert "48 hours" in mirror_sql
    assert "next_update_unix" not in mirror_sql
    # Compared against the database's clock, not Python's, so the two cannot
    # disagree about what "now" is.
    assert "now()" in mirror_sql


def test_dawarich_points_are_a_seven_day_window_not_all_time():
    # 7,244 all-time hid the only thing worth knowing: whether the phone is still
    # feeding it. 134 over 7 days is the starvation behind the missing visits.
    run = FakeRun([("FROM points", "134"), ("FROM trips", "4"), ("FROM visits", "183")])
    out = hs.fetch_dawarich(CFG, run)
    assert out == {"points_7d": 134, "trips": 4, "visits": 183}
    points_sql = [c for c in run.commands if "FROM points" in c][0]
    assert "7 * 86400" in points_sql
    # `timestamp` is an integer epoch column here, not a timestamptz.
    assert "EXTRACT(EPOCH FROM now())" in points_sql


def test_reactive_resume_reports_an_age_because_no_window_fits_a_cv(tmp_path):
    # "edited in 30 days" reads 0 here (newest edit five weeks back) and "in 90
    # days" reads all 14 — the disease this change cures. Days-since is never
    # 0-by-construction.
    pw = tmp_path / "pw"
    pw.write_text("secret\n")
    cfg = hs.Config(psql="PSQL", rxresume_pw_file=str(pw))
    run = FakeRun(
        [
            ("COUNT(*) FROM resume;", "14"),
            ("MAX(updated_at)", "36.4"),
            ("is_public", "0"),
        ]
    )
    assert hs.fetch_reactive_resume(cfg, run) == {
        "resumes": 14,
        "updated": 36,
        "public": 0,
    }


@pytest.mark.parametrize(("key", "gone"), sorted(RETIRED.items()))
def test_the_retired_fields_stay_retired(key, gone):
    # Every fetcher answers "1" to everything, so this checks the SHAPE of the
    # returned dict and nothing about the numbers.
    cfg = hs.Config(
        curl="CURL",
        sqlite="SQLITE",
        psql="PSQL",
        runuser="RUNUSER",
        env_file=str(_write_env()),
        rxresume_pw_file=str(_write_env()),
    )
    payload = json.dumps(
        {
            "ocs": {
                "data": {
                    "activeUsers": {"last24hours": 1},
                    "nextcloud": {
                        "storage": {"num_files": 1},
                        "shares": {"num_shares": 0},
                    },
                }
            }
        }
    )
    run = FakeRun([("CURL", payload), ("SQLITE", "1"), ("PSQL", "1")])
    assert gone & set(hs.FETCHERS[key](cfg, run)) == set()


# ── Aperture ──────────────────────────────────────────────────────────────────
#
# The one tile fed from off this host, and the only fetcher with durable state of
# its own: every counter Aperture exposes is all-time monotonic, so the tile's
# first two figures are RATES differenced against the previous reading.

METRICS = """\
# HELP aperture_captured_requests_total Total number of LLM requests ever captured.
# TYPE aperture_captured_requests_total counter
aperture_captured_requests_total{instance_id="26-04-23-b79145"} 237201
aperture_generations_tokens_total{instance_id="26-04-23-b79145",type="cache_read"} 8.17129133e+08
aperture_generations_tokens_total{instance_id="26-04-23-b79145",type="input"} 4.5939028e+07
aperture_generations_tokens_total{instance_id="26-04-23-b79145",type="output"} 2.784606e+06
aperture_generations_tokens_total{instance_id="26-04-23-b79145",type="reasoning"} 0
aperture_llm_tokens_total{instance_id="26-04-23-b79145",type="cache_read"} 8.17129133e+08
aperture_llm_tokens_total{instance_id="26-04-23-b79145",type="input"} 8.63068161e+08
aperture_llm_tokens_total{instance_id="26-04-23-b79145",type="output"} 2.784606e+06
"""

# input + cache_read + output + reasoning, per Aperture's own HELP text.
TOKENS_TOTAL = 817129133 + 45939028 + 2784606


def ap_cfg(tmp_path):
    return hs.Config(
        curl="CURL",
        state_dir=str(tmp_path),
        aperture_metrics_url="http://aperture/metrics",
    )


def ap_run():
    return FakeRun([("CURL", METRICS)])


def test_prometheus_parsing_handles_labels_scientific_notation_and_comments():
    m = hs.parse_prometheus(METRICS)
    assert "# HELP" not in str(m)
    series = {
        tuple(sorted(labels.items())): v
        for labels, v in m["aperture_generations_tokens_total"]
    }
    assert len(series) == 4
    assert (
        series[(("instance_id", "26-04-23-b79145"), ("type", "cache_read"))]
        == 817129133.0
    )


def test_token_total_does_not_double_count_the_cached_reads(tmp_path):
    # aperture_llm_tokens_total{input} already folds cache_read into input, so
    # summing both metric families counts 817M cached tokens twice.
    m = hs.parse_prometheus(METRICS)
    total = hs._prom_sum(
        m, "aperture_generations_tokens_total", label="type", values=hs._TOKEN_TYPES
    )
    assert total == TOKENS_TOTAL
    assert (
        total
        < hs._prom_sum(m, "aperture_llm_tokens_total", label="type", values=("input",))
        * 2
    )


def test_the_first_reading_falls_back_to_the_all_time_total(tmp_path):
    # THE REGRESSION THIS GUARDS: the first version rendered an em dash for both
    # fields, so on a daily refresh the tile showed nothing at all for 24h and gave
    # no way to tell "no baseline yet" from "broken". The total is tagged so the
    # unitless label is not mislabelling it.
    out = hs.fetch_aperture(ap_cfg(tmp_path), ap_run(), now=1_000_000)
    assert out["tokens"] == "866M total"
    assert out["requests"] == "237.2k total"
    # Stateless, so it works on the very first fetch: 817129133 / 863068161.
    assert out["cached"] == "95%"
    saved = json.loads((tmp_path / "aperture-counters.json").read_text())
    assert saved == {"at": 1_000_000, "tokens": TOKENS_TOTAL, "requests": 237201.0}


def test_a_day_later_the_delta_becomes_a_per_day_rate(tmp_path):
    now = 1_000_000 + 86400
    (tmp_path / "aperture-counters.json").write_text(
        json.dumps(
            {
                "at": 1_000_000,
                "tokens": TOKENS_TOTAL - 20_000_000,
                "requests": 237201 - 3000,
            }
        )
    )
    out = hs.fetch_aperture(ap_cfg(tmp_path), ap_run(), now=now)
    assert out["tokens"] == "20M/day"
    assert out["requests"] == "3.0k/day"
    # Baseline advanced, so tomorrow differences against today.
    assert json.loads((tmp_path / "aperture-counters.json").read_text())["at"] == now


def test_the_rate_is_normalised_so_a_half_day_gap_is_not_read_as_a_day(tmp_path):
    # The refresh loop is daily, but a restart can shorten the gap. Dividing by
    # elapsed days keeps the "per day" label true instead of under-reporting.
    now = 1_000_000 + 43200  # 12h
    (tmp_path / "aperture-counters.json").write_text(
        json.dumps(
            {
                "at": 1_000_000,
                "tokens": TOKENS_TOTAL - 10_000_000,
                "requests": 237201,
            }
        )
    )
    out = hs.fetch_aperture(ap_cfg(tmp_path), ap_run(), now=now)
    assert out["tokens"] == "20M/day"  # 10M in 12h = 20M/day


def test_a_gap_below_the_floor_keeps_the_last_rate_and_the_old_baseline(tmp_path):
    # Dividing a few minutes' delta by a few minutes of elapsed time turns
    # ordinary noise into a wild per-day figure.
    now = 1_000_000 + 600
    before = {
        "at": 1_000_000,
        "tokens": 1.0,
        "requests": 1.0,
        "tokens_per_day": 42_000_000,
        "requests_per_day": 1234,
    }
    (tmp_path / "aperture-counters.json").write_text(json.dumps(before))
    out = hs.fetch_aperture(ap_cfg(tmp_path), ap_run(), now=now)
    assert out["tokens"] == "42M/day"
    assert out["requests"] == "1.2k/day"
    assert json.loads((tmp_path / "aperture-counters.json").read_text()) == before


def test_a_counter_reset_reports_no_rate_rather_than_a_negative_one(tmp_path):
    # Aperture's counters are durable across restarts and purges, but a replaced
    # instance starts from zero. There is no meaningful delta across that.
    (tmp_path / "aperture-counters.json").write_text(
        json.dumps(
            {
                "at": 1_000_000,
                "tokens": 9e12,
                "requests": 9e9,
            }
        )
    )
    out = hs.fetch_aperture(ap_cfg(tmp_path), ap_run(), now=1_000_000 + 86400)
    assert out["tokens"] == "866M total"
    assert out["requests"] == "237.2k total"
    assert (
        json.loads((tmp_path / "aperture-counters.json").read_text())["tokens"]
        == TOKENS_TOTAL
    )


def test_the_aperture_baseline_is_not_published_on_the_tile(tmp_path):
    # A raw counter in the served payload would be a fourth field on a
    # three-field tile — the `locations` mistake this change also removes.
    out = hs.fetch_aperture(ap_cfg(tmp_path), ap_run(), now=1_000_000)
    assert set(out) == {"tokens", "requests", "cached"}


@pytest.mark.parametrize(
    ("n", "text"),
    [
        # The billions tier: without it this rendered "1,013M" — wider than the tile,
        # and a thousand-separator inside a unit that already means thousands of
        # thousands. The counter crossed a billion during this change's deployment.
        (1_012_647_234, "1.01B"),
        (2_500_000_000, "2.50B"),
        (999_400_000, "999M"),
        (865_900_000, "866M"),
        (20_000_000, "20M"),
        (15_641, "15.6k"),
        (3000, "3.0k"),
        (999, "999"),
        (0, "0"),
    ],
)
def test_compact_keeps_a_large_count_inside_a_tile(n, text):
    # homepage's `number` formatter renders 865900000 as "865,900,000", wider
    # than the tile it sits in.
    assert hs.compact(n) == text


# ── Backend health tiles: Pocket ID, Matrix bridges, Blocky, Hermes ───────────


def test_pocketid_counts_sign_ins_in_the_last_week_only():
    run = FakeRun([("SQLITE", "3")])
    out = hs.fetch_pocketid(CFG, run, now=1_000_000)
    assert out == {"users": 3, "apps": 3, "sign_ins_7d": 3}
    assert all("-readonly" in argv for argv, _ in run.calls)
    assert any("created_at > 395200" in c for c in run.commands)


def test_matrix_sums_bridges_and_skips_a_legacy_schema():
    cfg = hs.Config(
        runuser="RUNUSER", psql="PSQL", bridge_dbs=("b-ok", "b-idle", "b-old")
    )

    def run(argv, env=None):
        db = argv[argv.index("-d") + 1]
        if db == "b-old":
            raise RuntimeError("psql exited 1")
        return {"b-ok": "1|18|757\n", "b-idle": "0|2|0\n"}[db]

    assert hs.fetch_matrix(cfg, run) == {
        "linked": "1/3",
        "chats": 20,
        "messages_7d": 757,
    }


BLOCKY_METRICS = """\
# HELP blocky_query_total Number of total queries
blocky_query_total{client="a",type="A"} 600
blocky_query_total{client="b",type="AAAA"} 400
blocky_response_total{reason="BLOCKED (ads)",response_code="NXDOMAIN",response_type="BLOCKED"} 50
blocky_response_total{reason="RESOLVED (dns.google)",response_code="NOERROR",response_type="RESOLVED"} 900
blocky_response_total{reason="RESOLVED (quad9)",response_code="REFUSED",response_type="RESOLVED"} 48
blocky_error_total 2
"""


def test_blocky_reports_blocked_share_and_upstream_refusals():
    run = FakeRun([("metrics", BLOCKY_METRICS)])
    assert hs.fetch_blocky(CFG, run) == {
        "queries": "1.0k",
        "blocked": "5%",
        "failed": 50,
    }
    assert "blocky" in hs.LIVE_KEYS


def test_hermes_counts_every_profile_and_only_active_failures(tmp_path):
    def jobs(path, items):
        path.mkdir(parents=True)
        (path / "jobs.json").write_text(json.dumps({"jobs": items}))

    jobs(
        tmp_path / "cron",
        [
            {"enabled": True, "state": "scheduled", "last_status": "ok"},
            {"enabled": True, "state": "scheduled", "last_status": "error"},
            {"enabled": False, "state": "paused", "last_status": "error"},
        ],
    )
    jobs(
        tmp_path / "profiles" / "p1" / "cron",
        [{"enabled": True, "state": "scheduled", "last_status": "ok"}],
    )
    cfg = hs.Config(hermes_home=str(tmp_path))
    assert hs.fetch_hermes(cfg, FakeRun()) == {"jobs": 3, "paused": 1, "failing": 1}


# ── the header band: yesterday, agenda, listening ─────────────────────────────

JOURNAL_ENTRY = (
    "*Bureau, puis concert au parc.*\n\n"
    "### 📷 Photos - 12\n\n- [09:00](x)\n\n"
    "### 🧭 Déplacements - 3 trajets · 14,2 km\n\n- **08:10** 🚲 A → B · 5,0 km\n\n"
    "### 🚲 Vélo - 2 trajets · 9,9 km · 30 min\n\n- 🔥 3ᵉ jour d'affilée\n\n"
    "### 🎵 Musique - 40 titres · 2 h 15\n\n"
    "- **Band One** · Song A (2), Song B · 🔥 4ᵉ jour d'affilée\n- **Band Two** · Song C\n\n"
    "### 🎮 Jeux - 1 h 05\n\n- **Some Game** · 20:00-21:05 · 1 h 05 · 🔥 2ᵉ jour d'affilée\n\n"
    "[Voir la journée dans Dawarich](https://maps.example/map/v2?date=2026-03-02)\n\n"
    "### 🏠 Maison - ⚡ 4,1 kWh\n\n- 🔥 **Chauffage**: 2,3 kWh · Sdb 2,3\n"
)


def test_yesterday_reads_the_last_entry_s_summary_facts_and_streaks(tmp_path):
    state = {
        "2026-03-01": {"memo": "memos/old", "text": "*Avant.*"},
        "2026-03-02": {"memo": "memos/new", "text": JOURNAL_ENTRY},
        "2026-03-03": {},
        "_dispatch": {"memo": "x"},
    }
    (tmp_path / "days.json").write_text(json.dumps(state))
    got = hs.fetch_yesterday(hs.Config(journal_state=str(tmp_path / "days.json")), None)
    assert got["date"] == "2026-03-02"
    assert got["memo"] == "memos/new"
    # No `summary` field in the state: the entry's italic first line stands in.
    assert got["summary"] == "Bureau, puis concert au parc."
    assert got["facts"] == [
        # Déplacements (every trip) wins over Vélo.
        {"kind": "km", "value": "14,2 km", "label": "3 trajets"},
        {"kind": "music", "value": "2 h 15", "label": "40 titres"},
        # The total over the day's games, not the top one.
        {"kind": "games", "value": "1 h 05", "label": "1 jeu"},
        {"kind": "photos", "value": "12", "label": "photos"},
    ]
    # The heating line carries a 🔥 too, but it is not a streak.
    assert got["streaks"] == [
        {"subject": "Vélo", "text": "3ᵉ jour d'affilée"},
        {"subject": "Band One", "text": "4ᵉ jour d'affilée"},
        {"subject": "Some Game", "text": "2ᵉ jour d'affilée"},
    ]


def test_yesterday_offers_the_day_s_map_and_serves_it(tmp_path):
    (tmp_path / "days.json").write_text(
        json.dumps({"2026-03-02": {"memo": "m", "text": JOURNAL_ENTRY}})
    )
    cfg = hs.Config(journal_state=str(tmp_path / "days.json"))
    got = hs.fetch_yesterday(cfg, None)
    assert (got["map"], got["dawarich"]) == (
        False,
        "https://maps.example/map/v2?date=2026-03-02",
    )
    (tmp_path / "maps").mkdir()
    for theme in ("black", "white"):
        (tmp_path / "maps" / f"2026-03-02-{theme}.jpg").write_bytes(theme.encode())
    assert hs.fetch_yesterday(cfg, None)["map"] is True

    handler = hs.make_handler(hs.Stats(), cfg, None)

    def get(path):
        h = handler.__new__(handler)
        h.path, h.wfile, sent = path, io.BytesIO(), []
        h.send_response = h.send_error = lambda code, *a: sent.append(code)
        h.send_header = lambda *a: None
        h.end_headers = lambda: None
        h.do_GET()
        return sent[0], h.wfile.getvalue()

    assert get("/yesterday-map/2026-03-02-white.jpg") == (200, b"white")
    assert get("/yesterday-map/2026-03-01-white.jpg")[0] == 404
    # Anything else is a stats key: no way out of maps/.
    assert get("/yesterday-map/../days.json")[0] == 200
    assert b"2026-03-02" not in get("/yesterday-map/../days.json")[1]


def test_yesterday_prefers_the_stored_summary_and_survives_an_empty_journal(tmp_path):
    path = tmp_path / "days.json"
    path.write_text(
        json.dumps(
            {"2026-03-02": {"memo": "m", "summary": "Court.", "text": "*Long.*"}}
        )
    )
    cfg = hs.Config(journal_state=str(path))
    assert hs.fetch_yesterday(cfg, None)["summary"] == "Court."
    path.write_text(json.dumps({"_dispatch": {}}))
    assert hs.fetch_yesterday(cfg, None) == {"date": None}


def caldata(ics):
    return (
        '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" '
        'xmlns:c="urn:ietf:params:xml:ns:caldav"><d:response><d:href>/e.ics</d:href>'
        f"<d:propstat><d:prop><c:calendar-data>{ics}</c:calendar-data></d:prop>"
        "</d:propstat></d:response></d:multistatus>"
    )


def vevent(start, end, summary, extra=""):
    return (
        f"BEGIN:VEVENT\r\nDTSTART{start}\r\nDTEND{end}\r\nSUMMARY:{summary}\r\n"
        f"{extra}END:VEVENT\r\n"
    )


AGENDA_ICS = (
    "BEGIN:VCALENDAR\r\n"
    + vevent(":20260819T190000Z", ":20260819T200000Z", "Ongoing call")
    + vevent(":20260819T150000Z", ":20260819T160000Z", "Already over")
    + vevent(":20260821T080000Z", ":20260821T090000Z", "Dentist\\, early")
    + vevent(
        ";TZID=Europe/Paris:20260820T090000",
        ";TZID=Europe/Paris:20260820T100000",
        "Long title that\r\n  folds",
    )
    + vevent(";VALUE=DATE:20260819", ";VALUE=DATE:20260822", "Guests")
    + vevent(
        ":20260820T120000Z", ":20260820T130000Z", "Cancelled", "STATUS:CANCELLED\r\n"
    )
    + "END:VCALENDAR\r\n"
)


def test_agenda_lists_upcoming_events_in_local_time(tmp_path):
    cfg = calino_cfg(tmp_path)
    run = FakeRun([("propfind", CALDAV_HOME_XML), ("VEVENT", caldata(AGENDA_ICS))])
    got = hs.fetch_agenda(cfg, run, now=NOW)["events"]
    assert got == [
        {
            "title": "Guests",
            "start": "2026-08-19",
            "end": "2026-08-22",
            "all_day": True,
        },
        {
            "title": "Ongoing call",
            "start": "2026-08-19T21:00:00+02:00",
            "end": "2026-08-19T22:00:00+02:00",
            "all_day": False,
        },
        {
            "title": "Long title that folds",
            "start": "2026-08-20T09:00:00+02:00",
            "end": "2026-08-20T10:00:00+02:00",
            "all_day": False,
        },
        {
            "title": "Dentist, early",
            "start": "2026-08-21T10:00:00+02:00",
            "end": "2026-08-21T11:00:00+02:00",
            "all_day": False,
        },
    ]
    # Only event calendars are asked, from now to local midnight seven days on,
    # with recurrences expanded by the server.
    reports = [c for c in run.commands if "VEVENT" in c]
    assert len(reports) == 1 and "calendars/nsimon/personal/" in reports[0]
    assert '<c:expand start="20260819T183000Z" end="20260825T220000Z"/>' in reports[0]


def test_agenda_caps_the_list(tmp_path):
    ics = "BEGIN:VCALENDAR\r\n" + "".join(
        vevent(f":202608{d}T080000Z", f":202608{d}T090000Z", f"E{d}")
        for d in range(20, 26)
    )
    run = FakeRun(
        [("propfind", CALDAV_HOME_XML), ("VEVENT", caldata(ics + "END:VCALENDAR"))]
    )
    got = hs.fetch_agenda(calino_cfg(tmp_path), run, now=NOW, limit=3)["events"]
    assert [e["title"] for e in got] == ["E20", "E21", "E22"]


def test_agenda_keeps_a_meeting_link_from_any_of_its_fields(tmp_path):
    ics = (
        "BEGIN:VCALENDAR\r\n"
        + vevent(
            ":20260820T080000Z",
            ":20260820T090000Z",
            "Standup",
            "X-GOOGLE-CONFERENCE:https://meet.google.com/abc-defg-hij\r\n",
        )
        + vevent(
            ":20260821T080000Z",
            ":20260821T090000Z",
            "Review",
            "DESCRIPTION:Join: https://example.zoom.us/j/123?pwd=x\\nthanks\r\n",
        )
        + vevent(":20260822T080000Z", ":20260822T090000Z", "Lunch", "LOCATION:Cafe\r\n")
        + "END:VCALENDAR"
    )
    run = FakeRun([("propfind", CALDAV_HOME_XML), ("VEVENT", caldata(ics))])
    got = hs.fetch_agenda(calino_cfg(tmp_path), run, now=NOW)["events"]
    assert [e.get("meet") for e in got] == [
        "https://meet.google.com/abc-defg-hij",
        "https://example.zoom.us/j/123?pwd=x",
        None,
    ]


WORK_ICS = """BEGIN:VCALENDAR\r
BEGIN:VEVENT\r
UID:weekly\r
DTSTART;TZID=Europe/Paris:20260810T093000\r
DTEND;TZID=Europe/Paris:20260810T094500\r
RRULE:FREQ=WEEKLY;BYDAY=MO,TH\r
SUMMARY:Weekly sync\r
X-GOOGLE-CONFERENCE:https://meet.google.com/aaa-bbbb-ccc\r
ATTENDEE;PARTSTAT=ACCEPTED:mailto:me@example.com\r
ATTENDEE;PARTSTAT=ACCEPTED:mailto:other@example.com\r
END:VEVENT\r
BEGIN:VEVENT\r
UID:declined\r
DTSTART:20260821T120000Z\r
DTEND:20260821T130000Z\r
SUMMARY:Declined thing\r
ATTENDEE;PARTSTAT=DECLINED:mailto:me@example.com\r
ATTENDEE;PARTSTAT=ACCEPTED:mailto:third@example.com\r
END:VEVENT\r
BEGIN:VEVENT\r
UID:solo\r
DTSTART:20260824T120000Z\r
DTEND:20260824T130000Z\r
SUMMARY:Focus\r
ATTENDEE;PARTSTAT=ACCEPTED:mailto:me@example.com\r
END:VEVENT\r
END:VCALENDAR\r
"""


def test_agenda_adds_the_mirrored_work_feed_expanded_without_declined(tmp_path):
    feed = tmp_path / "work.ics"
    feed.write_text(WORK_ICS)
    cfg = dataclasses.replace(calino_cfg(tmp_path), agenda_feeds=(str(feed),))
    run = FakeRun([("propfind", CALDAV_HOME_XML), ("VEVENT", caldata(AGENDA_ICS))])
    got = hs.fetch_agenda(cfg, run, now=NOW, limit=20)["events"]
    work = [e for e in got if e["title"] in ("Weekly sync", "Declined thing", "Focus")]
    # Thursday 20 and Monday 24 occurrences, in order with the personal events;
    # the owner (on most events) declined the 21st.
    assert [(e["title"], e["start"]) for e in work] == [
        ("Weekly sync", "2026-08-20T09:30:00+02:00"),
        ("Weekly sync", "2026-08-24T09:30:00+02:00"),
        ("Focus", "2026-08-24T14:00:00+02:00"),
    ]
    assert work[0]["meet"] == "https://meet.google.com/aaa-bbbb-ccc"
    assert "meet" not in work[2]
    assert [e["title"] for e in got][:2] == ["Guests", "Ongoing call"]


def test_agenda_survives_a_missing_feed(tmp_path):
    cfg = dataclasses.replace(
        calino_cfg(tmp_path), agenda_feeds=(str(tmp_path / "gone.ics"),)
    )
    run = FakeRun([("propfind", CALDAV_HOME_XML), ("VEVENT", caldata(AGENDA_ICS))])
    assert len(hs.fetch_agenda(cfg, run, now=NOW)["events"]) == 4


def test_onecli_counts_the_last_hour():
    run = FakeRun([("request_logs", "42|3|19\n")])
    assert hs.fetch_onecli(hs.Config(), run) == {
        "brokered": "42/h",
        "errors": "3/h",
        "credentials": 19,
    }


def spotify_cfg(tmp_path, **kw):
    env = tmp_path / "spotify.env"
    env.write_text(
        "SPOTIFY_CLIENT_ID=id\nSPOTIFY_CLIENT_SECRET=secret\nSPOTIFY_REFRESH_TOKEN=rt\n"
    )
    return hs.Config(spotify_env_file=str(env), **kw)


PLAYED = {
    "items": [
        {
            "played_at": "2026-12-09T17:20:00.123Z",
            "track": {
                "name": "Song A",
                "artists": [{"name": "Band One"}, {"name": "Guest"}],
                "album": {
                    "images": [{"url": "https://img/640"}, {"url": "https://img/300"}]
                },
                "external_urls": {"spotify": "https://open/t1"},
            },
        }
    ]
}


def test_listening_reads_the_last_play_from_spotify(tmp_path, monkeypatch):
    monkeypatch.setitem(hs._spotify_token, "value", None)
    op = FakeOpener([json_reply({"access_token": "tok"}), json_reply(PLAYED)])
    got = hs.fetch_listening(spotify_cfg(tmp_path), FakeRun(), opener=op)
    assert got == {
        "tracks": [
            {
                "title": "Song A",
                "artists": "Band One, Guest",
                "at": 1796836800,  # 2026-12-09T17:20:00Z
                "cover": "https://img/300",
                "url": "https://open/t1",
            }
        ],
        "source": "spotify",
    }
    assert op.requests[0].full_url == "https://accounts.spotify.com/api/token"
    assert op.requests[1].full_url.endswith("/me/player/recently-played?limit=1")
    assert op.requests[1].get_header("Authorization") == "Bearer tok"


def test_listening_keeps_the_access_token_until_it_expires(tmp_path, monkeypatch):
    monkeypatch.setitem(hs._spotify_token, "value", None)
    op = FakeOpener([json_reply({"access_token": "tok"}), json_reply(PLAYED)])
    cfg = spotify_cfg(tmp_path)
    hs.fetch_listening(cfg, FakeRun(), opener=op)
    hs.fetch_listening(cfg, FakeRun(), opener=op)
    urls = [r.full_url for r in op.requests]
    assert sum("api/token" in u for u in urls) == 1 and len(urls) == 3


def test_listening_falls_back_to_ryot_when_spotify_fails(tmp_path, monkeypatch):
    monkeypatch.setitem(hs._spotify_token, "value", None)
    (tmp_path / "artists.json").write_text(json.dumps({"t1": "Band One, Guest"}))
    rows = [
        {
            "title": "Song | A",
            "track": "t1",
            "at": 1700000000,
            "cover": "https://img/1",
            "url": "https://open/t1",
        }
    ]

    def down():
        raise urllib.error.URLError("offline")

    run = FakeRun([("entity_schema_slug = 'music'", json.dumps(rows))])
    cfg = spotify_cfg(
        tmp_path,
        psql="PSQL",
        runuser="RUNUSER",
        spotify_artists=str(tmp_path / "artists.json"),
    )
    assert hs.fetch_listening(cfg, run, opener=FakeOpener([down])) == {
        "tracks": [
            {
                "title": "Song | A",
                "artists": "Band One, Guest",
                "at": 1700000000,
                "cover": "https://img/1",
                "url": "https://open/t1",
            }
        ],
        "source": "ryot",
    }
    # Read as the postgres superuser from Ryot's database, newest first.
    (cmd,) = run.commands
    assert cmd.startswith("RUNUSER -u postgres -- PSQL -d ryotv2")
    assert "ORDER BY ev.occurred_at DESC" in cmd and "LIMIT 1" in cmd


def test_listening_without_spotify_or_the_artist_cache(tmp_path, monkeypatch):
    monkeypatch.setitem(hs._spotify_token, "value", None)
    run = FakeRun([("entity_schema_slug", "[]")])
    cfg = hs.Config(
        spotify_env_file=str(tmp_path / "none.env"),
        spotify_artists=str(tmp_path / "missing.json"),
    )
    assert hs.fetch_listening(cfg, run) == {"tracks": [], "source": "ryot"}


def test_the_band_keys_are_live():
    assert {"yesterday", "agenda", "listening"} <= hs.LIVE_KEYS


def week_cfg(tmp_path):
    (tmp_path / "artists.json").write_text(
        json.dumps({"t1": "Band One, Guest", "t2": "Band Two", "t3": "Band One"})
    )
    return hs.Config(
        psql="PSQL", runuser="RUNUSER", spotify_artists=str(tmp_path / "artists.json")
    )


def test_week_totals_per_day_and_ranks_artists_and_games(tmp_path):
    now = datetime.datetime(
        2030, 1, 10, 18, 0, tzinfo=zoneinfo.ZoneInfo("Europe/Paris")
    )
    row = lambda line, name, ext, day, plays, minutes, cover="": {  # noqa: E731
        "line": line,
        "name": name,
        "ext": ext,
        "cover": cover,
        "url": "",
        "day": day,
        "plays": plays,
        "minutes": minutes,
    }
    rows = [
        row("music", "Song 1", "t1", "2030-01-10", 3, 12, "https://img/1"),
        row("music", "Song 3", "t3", "2030-01-04", 2, 8, "https://img/3"),
        row("music", "Song 2", "t2", "2030-01-09", 4, 14),
        row("music", "Old", "t1", "2030-01-03", 9, 30),  # outside the 7 days
        row(
            "games",
            "Game A",
            "",
            "2030-01-09",
            2,
            90,
            "https://images.igdb.com/igdb/image/upload/t_original/ab1.jpg",
        ),
        row("games", "Game B", "", "2030-01-10", 1, 120),
        row(
            "shows",
            "Show X",
            "",
            "2030-01-08",
            2,
            100,
            "https://image.tmdb.org/t/p/original/x.jpg",
        ),
        row("shows", "Show X", "", "2030-01-09", 1, 50),
        row("shows", "Movie Y", "", "2030-01-10", 1, 120),
    ]
    last = [
        {
            "line": "shows",
            "name": "Show X",
            "sub": "Episode 3",
            "at": 1894287600,
            "minutes": 50,
            "cover": "https://image.tmdb.org/t/p/original/x.jpg",
            "url": "https://tmdb/x",
        }
    ]
    run = FakeRun([("video-game", json.dumps({"rows": rows, "last": last}))])
    got = hs.fetch_week(week_cfg(tmp_path), run, now=now)
    assert got["days"][0] == "2030-01-04" and got["days"][-1] == "2030-01-10"
    m = got["music"]
    assert m["minutes"] == [8, 0, 0, 0, 0, 14, 12] and m["total"] == 34
    # Band One gathers t1 and t3 under its first artist; the cover is its most played track's.
    assert [(a["name"], a["plays"]) for a in m["top"]] == [
        ("Band One", 5),
        ("Band Two", 4),
    ]
    assert m["top"][0]["cover"] == "https://img/1"
    g = got["games"]
    assert g["total"] == 210 and g["count"] == 2
    assert [x["name"] for x in g["top"]] == [
        "Game B",
        "Game A",
    ]  # ranked by time played
    assert g["top"][1]["cover"].endswith("/t_thumb_2x/ab1.jpg")
    # Episodes count under their show; the line ranks by time watched.
    sh = got["shows"]
    assert sh["total"] == 270 and sh["plays"] == 4 and sh["count"] == 2
    assert [(x["name"], x["minutes"]) for x in sh["top"]] == [
        ("Show X", 150),
        ("Movie Y", 120),
    ]
    assert sh["top"][0]["cover"].endswith("/t/p/w185/x.jpg")
    # Each line's last play survives a quiet week; music has none (Spotify's).
    assert sh["last"]["sub"] == "Episode 3"
    assert sh["last"]["cover"].endswith("/t/p/w185/x.jpg")
    assert "last" not in m and "last" not in g
    # The window starts at local midnight, in the page's time zone.
    cmd = next(c for c in run.commands if "ryotv2" in c)
    assert "2030-01-04T00:00:00+01:00" in cmd and "AT TIME ZONE 'Europe/Paris'" in cmd


def test_week_says_a_line_is_behind_from_its_connector_unit(tmp_path):
    now = datetime.datetime(
        2030, 1, 10, 18, 0, tzinfo=zoneinfo.ZoneInfo("Europe/Paris")
    )
    t = int(now.timestamp())
    run = FakeRun(
        [
            ("video-game", "{}"),
            # Ran fine 4 h ago: past spotify-to-ryot's 2 h pace plus slack.
            (
                "spotify-to-ryot",
                f"Result=success\nExecMainExitTimestamp=@{t - 4 * 3600}\n",
            ),
            # Ran 10 min ago but failed: behind at once.
            ("steam-to-ryot", f"Result=exit-code\nExecMainExitTimestamp=@{t - 600}\n"),
        ]
    )
    got = hs.fetch_week(week_cfg(tmp_path), run, now=now)
    assert (got["music"]["synced"], got["music"]["stale"]) == (t - 4 * 3600, True)
    assert (got["games"]["synced"], got["games"]["stale"]) == (t - 600, True)
    assert got["music"]["top"] == [] and got["music"]["minutes"] == [0] * 7


def test_week_line_is_fresh_after_a_recent_successful_run(tmp_path):
    now = datetime.datetime(
        2030, 1, 10, 18, 0, tzinfo=zoneinfo.ZoneInfo("Europe/Paris")
    )
    t = int(now.timestamp())
    run = FakeRun(
        [
            ("video-game", "{}"),
            ("spotify-to-ryot", f"Result=success\nExecMainExitTimestamp=@{t - 3600}\n"),
            ("steam-to-ryot", f"Result=success\nExecMainExitTimestamp=@{t - 120}\n"),
        ]
    )
    got = hs.fetch_week(week_cfg(tmp_path), run, now=now)
    assert got["music"]["stale"] is False and got["games"]["stale"] is False


def test_live_keys_are_refetched_at_most_once_per_ttl(monkeypatch):
    calls = []
    monkeypatch.setattr(
        hs, "run_fetcher", lambda cfg, run, stats, key, log=None: calls.append(key)
    )
    monkeypatch.setattr(hs, "_live_at", {})
    clock = [1000.0]
    monkeypatch.setattr(hs.time, "monotonic", lambda: clock[0])
    stats = hs.Stats()
    handler = hs.make_handler(stats, cfg=object(), run=None)

    def get(path):
        h = handler.__new__(handler)
        h.path = path
        h.wfile = io.BytesIO()
        h.send_response = h.send_header = lambda *a: None
        h.end_headers = lambda: None
        h.do_GET()

    get("/week")
    get("/week")
    clock[0] += hs.LIVE_TTL["week"]
    get("/week")
    assert calls == ["week", "week"]
    assert "week" in hs.LIVE_KEYS
