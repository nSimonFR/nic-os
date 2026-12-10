import json
import base64
from datetime import date, datetime, timedelta
from zoneinfo import ZoneInfo

import pytest

from conftest import FakeOpener, json_reply
from nicos_scripts.connectors import journal_sources as js

TZ = ZoneInfo("Europe/Paris")
LO = datetime(2026, 10, 20, 4, tzinfo=TZ)
HI = LO + timedelta(days=1)
ME = "me@work.example"


def ics(*events):
    return (
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:test\r\n"
        + "".join(events)
        + "END:VCALENDAR\r\n"
    ).encode()


def vevent(uid, start, end, title, attendees=(), extra=""):
    att = "".join(
        f"ATTENDEE;CUTYPE={c};PARTSTAT={p}:mailto:{m}\r\n" for m, c, p in attendees
    )
    return (
        f"BEGIN:VEVENT\r\nUID:{uid}\r\nDTSTART;TZID=Europe/Paris:{start}\r\n"
        f"DTEND;TZID=Europe/Paris:{end}\r\nSUMMARY:{title}\r\n{att}{extra}END:VEVENT\r\n"
    )


def person(m, p="ACCEPTED"):
    return (m, "INDIVIDUAL", p)


DAY = [
    ics(
        vevent(
            "standup",
            "20261019T093000",
            "20261019T094500",
            "Standup",
            [person(ME), person("a@x"), person("b@x")],
            "RRULE:FREQ=DAILY;COUNT=5\r\n",
        )
    ),
    ics(
        vevent(
            "sync",
            "20261020T100000",
            "20261020T110000",
            "Sync",
            [
                person(ME),
                person("c@x"),
                ("room-1@resource.calendar.google.com", "RESOURCE", "ACCEPTED"),
            ],
        )
    ),
    ics(
        vevent(
            "overlap",
            "20261020T103000",
            "20261020T113000",
            "Overlap",
            [person(ME), person("a@x")],
        )
    ),
    ics(
        vevent(
            "declined",
            "20261020T140000",
            "20261020T150000",
            "Nope",
            [person(ME, "DECLINED"), person("d@x")],
        )
    ),
    ics(
        vevent(
            "focus", "20261020T160000", "20261020T170000", "Focus block", [person(ME)]
        )
    ),
    ics(
        vevent(
            "gone",
            "20261020T170000",
            "20261020T180000",
            "Cancelled",
            [person(ME), person("e@x")],
            "STATUS:CANCELLED\r\n",
        )
    ),
]


def test_expand_unrolls_recurrences_and_drops_cancelled():
    events = js.expand(DAY, LO, HI, TZ)
    assert [e.title for e in events] == [
        "Standup",
        "Sync",
        "Overlap",
        "Nope",
        "Focus block",
    ]
    assert events[0].start == datetime(2026, 10, 20, 9, 30, tzinfo=TZ)


def test_owner_is_the_attendee_on_most_events():
    assert js.owner(js.expand(DAY, LO, HI, TZ)) == ME


def test_work_summary_merges_overlaps_skips_declined_rooms_and_solo_blocks():
    n, minutes, people = js.work_summary(js.expand(DAY, LO, HI, TZ), LO, HI, ME)
    # standup 15 min + sync 10:00-11:30 merged with overlap = 105 min; Nope declined; Focus solo
    assert (n, minutes, people) == (3, 105, 3)  # a, b, c — not the room, not d


def test_meeting_lines_list_what_the_summary_counts():
    lines = js.meeting_lines(js.expand(DAY, LO, HI, TZ), LO, HI, ME, TZ)
    assert len(lines) == 3 and all(
        l.startswith("- **") and " personne" in l for l in lines
    )
    assert not any("Nope" in l or "Focus" in l for l in lines)


def test_calendar_titles_do_not_become_memos_tags():
    ev = ics(vevent("d", "20261020T190000", "20261020T210000", "Point #3 #standup"))
    lines = js.personal_lines(js.expand([ev], LO, HI, TZ), TZ)
    assert lines == ["- **19:00-21:00** Point \\#3 \\#standup"]
    assert js.untagged(js.untagged("#a")) == "\\#a"


def test_no_meetings_is_none():
    assert js.work_summary([], LO, HI, ME) is None


def test_personal_lines_all_day_first():
    allday = ics(
        "BEGIN:VEVENT\r\nUID:x\r\nDTSTART;VALUE=DATE:20261020\r\nDTEND;VALUE=DATE:20261021\r\n"
        "SUMMARY:Holiday\r\nEND:VEVENT\r\n"
    )
    dinner = ics(vevent("d", "20261020T190000", "20261020T210000", "Dinner"))
    events = js.expand([dinner, allday], LO, HI, TZ)
    assert js.personal_lines(events, TZ) == [
        "- **Journée** Holiday",
        "- **19:00-21:00** Dinner",
    ]


def test_all_day_event_of_the_next_date_is_not_on_this_journal_day():
    # The day runs to 04:00, which overlaps the next date's all-day events.
    def allday(uid, d0, d1):
        return ics(
            f"BEGIN:VEVENT\r\nUID:{uid}\r\nDTSTART;VALUE=DATE:{d0}\r\n"
            f"DTEND;VALUE=DATE:{d1}\r\nSUMMARY:{uid}\r\nEND:VEVENT\r\n"
        )

    blobs = [
        allday("tomorrow", "20261021", "20261024"),
        allday("today", "20261020", "20261021"),
        allday("ongoing", "20261018", "20261022"),
    ]
    assert [e.title for e in js.expand(blobs, LO, HI, TZ)] == ["ongoing", "today"]


def test_calendar_blobs_decodes_and_filters_by_name():
    sent = []

    def run(cmd):
        sent.append(cmd[cmd.index("-c") + 1])
        return base64.b64encode(b"BEGIN:VCALENDAR").decode() + "\n"

    assert js.calendar_blobs(run, ["PERSO", "O'Brien"], 100, 200) == [
        b"BEGIN:VCALENDAR"
    ]
    assert (
        "'PERSO', 'O''Brien'" in sent[0] and "< 200" in sent[0] and "> 100" in sent[0]
    )
    assert "o.deleted_at IS NULL" in sent[0]  # trashed events stay in the table


def test_weather_line():
    op = FakeOpener(
        [
            json_reply(
                {
                    "daily": {
                        "weather_code": [61],
                        "temperature_2m_min": [5.6],
                        "temperature_2m_max": [12.6],
                        "precipitation_sum": [0.3],
                    }
                }
            )
        ]
    )
    assert (
        js.weather_line(date(2026, 10, 19), 48.8566, 2.3522, op)
        == "🌧 Pluie légère · 6-13 °C · 0,3 mm"
    )
    assert (
        "start_date=2026-10-19" in op.last.full_url
        and "timezone=Europe%2FParis" in op.last.full_url
    )
    dry = FakeOpener(
        [
            json_reply(
                {
                    "daily": {
                        "weather_code": [0],
                        "temperature_2m_min": [3],
                        "temperature_2m_max": [9],
                        "precipitation_sum": [0],
                    }
                }
            )
        ]
    )
    assert (
        js.weather_line(date(2026, 10, 19), 48.8, 2.3, dry) == "☀️ Ciel dégagé · 3-9 °C"
    )


def test_mirrored_calendars_are_merged_keeping_the_fuller_title():
    a = ics(vevent("p", "20261020T170000", "20261020T180000", "Heure de conduite"))
    b = ics(
        vevent(
            "g",
            "20261020T170000",
            "20261020T180000",
            "Heure de conduite — En Voiture Simone",
        )
    )
    c = ics(vevent("o", "20261020T170000", "20261020T180000", "Something else"))
    lines = js.personal_lines(js.expand([a, b, c], LO, HI, TZ), TZ)
    assert sorted(lines) == [
        "- **17:00-18:00** Heure de conduite — En Voiture Simone",
        "- **17:00-18:00** Something else",
    ]


def test_music_section_top_artists_tracks_and_rest():
    L = js.Listen
    plays = [
        L("A1", "A", 3600),
        L("B1", "B", 60),
        L("A2", "A", 60),
        L("A1", "A", 60),
        L("A3", "A", 0),
        L("A4", "A", 0),
        L("X", "", 0),
        *[L(f"T{i}", f"Z{i}", 0) for i in range(5)],
    ]
    head, lines = js.music_section(plays, top=3)
    assert head == "12 titres · 1 h 03"
    assert lines[0] == "- **A** · A1 (2), A2, A3 …"
    _, replays = js.music_section([L("x", "A", 0), L("y", "A", 0), L("y", "A", 0)])
    assert replays == ["- **A** · y (2), x"]  # replays first
    assert lines[1:] == [
        "- **B** · B1",
        "- **Artiste inconnu** · X",
        "- *et 5 autres artistes*",
    ]


def test_screen_section_films_and_episode_runs():
    S = js.Screen
    t = LO.timestamp()
    screens = [
        S(
            t + 9 * 3600,
            "show-episode",
            "YOU WERE MY HERO",
            "INVINCIBLE",
            3,
            4,
            minutes=50,
        ),
        S(t + 15 * 3600, "show-episode", "A", "INVINCIBLE", 3, 5, minutes=49),
        S(t + 16 * 3600, "show-episode", "B", "INVINCIBLE", 3, 6, minutes=55),
        S(t + 19 * 3600, "movie", "Amélie", year="2001", minutes=122),
    ]
    head, lines = js.screen_section(screens, TZ)
    assert head == "1 film · 3 épisodes · 4 h 36"
    assert (
        lines
        == [
            "- **13:00** 📺 **Invincible** · S03E04 · You Were My Hero",  # gap > 3 h: own line
            "- **19:00-20:00** 📺 **Invincible** · S03E05-E06",
            "- **23:00** 🎬 **Amélie** (2001)",
        ]
    )


def test_game_sessions_sum_per_game():
    assert js.game_sessions(
        [(1, "A", 60, False), (2, "B", 600, False), (3, "A", 60, False)]
    ) == [("B", 600, None), ("A", 120, None)]
    assert js.game_section([("A", 3600, None)], {"A": "🔥 3ᵉ jour d'affilée"}) == (
        "1 h 00",
        ["- **A** · 1 h 00 · 🔥 3ᵉ jour d'affilée"],
    )


def test_a_game_spans_its_timed_plays_and_drops_the_hours_when_one_is_untimed():
    assert js.game_sessions([(1000, "A", 100, True), (5000, "A", 600, True)]) == [
        ("A", 700, ((900, 1000), (4400, 5000)))
    ]
    assert js.game_sessions([(1000, "A", 100, True), (5000, "A", 600, False)]) == [
        ("A", 700, None)
    ]


def test_activity_section_needs_steps_and_skips_empty_lines():
    assert js.activity_section({}) is None
    assert (
        js.activity_section({"step_count": 12345.6, "distance_walking_running": 50})
        == "12 346 pas"
    )


DISPATCH = """# Dispatch for nSimonFR/nic-os

Un seul correctif ce jour-là, côté CI : les merges automatiques déclenchent enfin le déploiement.

## [nSimonFR/nic-os](https://github.com/nSimonFR/nic-os)

### CI

- Activation de l'auto-merge via un PAT, afin que les merges déclenchent le déploiement.

Un petit correctif, mais il referme la boucle : plus de merge silencieux sans déploiement.
"""
IDLE = """# Engineering Dispatch

Aucune activité n'a été enregistrée pour la période.

## Aucun dépôt couvert

### Résumé

- Aucun commit à signaler.
"""


def test_clean_dispatch_keeps_intro_and_bullets_only():
    assert js.clean_dispatch(DISPATCH) == [
        "Un seul correctif ce jour-là, côté CI : les merges automatiques déclenchent enfin le déploiement.",
        "",
        "**nic-os**",
        "",
        "*CI*",
        "",
        "- Activation de l'auto-merge via un PAT, afin que les merges déclenchent le déploiement.",
    ]
    assert js.clean_dispatch(IDLE) == []


def test_notes_summary_keeps_one_intro_per_repo():
    notes = js.clean_dispatch(DISPATCH)
    assert js.notes_summary(notes + [""] + notes) == [notes[0], notes[0]]
    assert js.notes_summary(["**r**", "", "*CI*", "", "- x", "*Docs*"]) == [
        "**r** : CI, Docs"
    ]
    two = ["Intro.", "", "**a**", "*CI*", "- x", "", "**b**", "*Docs*", "- y"]
    assert js.notes_summary(two) == ["Intro."]
    assert js.notes_summary(two[2:]) == ["**a** : CI", "**b** : Docs"]
    assert js.notes_summary([]) == []


def test_dispatch_notes_skips_repos_without_commits():
    calls = []

    def run(cmd):
        calls.append(cmd)
        if "log" in cmd:
            return "" if "/quiet" in cmd else "abc123\n"
        return DISPATCH

    notes = js.dispatch_notes(run, ["/quiet", "/busy"], 100, 200)
    assert notes[0].startswith("Un seul correctif")
    entire = [c for c in calls if "-l" in c]
    assert (
        len(entire) == 1
        and "cd /busy && entire dispatch --local --all-branches" in entire[0][-1]
    )
    assert "--voice 'concis, en français'" in entire[0][-1]
    assert [c for c in calls if "log" in c][0][:4] == ["runuser", "-u", "nsimon", "--"]


def test_weather_reads_the_archive_for_old_days():
    reply = {
        "daily": {
            "weather_code": [0],
            "temperature_2m_min": [9],
            "temperature_2m_max": [14],
            "precipitation_sum": [0],
        }
    }
    op = FakeOpener([json_reply(reply), json_reply(reply)])
    js.weather_line(date(2026, 4, 30), 48.85, 2.35, op, today=date(2026, 10, 26))
    js.weather_line(date(2026, 10, 20), 48.85, 2.35, op, today=date(2026, 10, 26))
    assert op.requests[0].full_url.startswith(
        "https://archive-api.open-meteo.com/v1/archive?"
    )
    assert op.requests[1].full_url.startswith("https://api.open-meteo.com/v1/forecast?")


def test_weather_falls_back_when_the_api_has_no_values():
    empty = {
        "daily": {
            "weather_code": [None],
            "temperature_2m_min": [None],
            "temperature_2m_max": [None],
            "precipitation_sum": [None],
        }
    }
    full = {
        "daily": {
            "weather_code": [3],
            "temperature_2m_min": [17.2],
            "temperature_2m_max": [31.6],
            "precipitation_sum": [0],
        }
    }
    op = FakeOpener([json_reply(empty), json_reply(full)])
    assert (
        js.weather_line(date(2026, 8, 5), 48.85, 2.35, op, today=date(2026, 10, 27))
        == "☁️ Couvert · 17-32 °C"
    )
    assert op.requests[0].full_url.startswith("https://api.open-meteo.com/v1/forecast?")
    assert op.requests[1].full_url.startswith(
        "https://archive-api.open-meteo.com/v1/archive?"
    )
    with pytest.raises(ValueError):
        js.weather_line(
            date(2026, 8, 5),
            48.85,
            2.35,
            FakeOpener([json_reply(empty)]),
            today=date(2026, 10, 27),
        )


CLOUD_DISPATCH = """# Dispatch : api

Une journée sur l'API : la pagination des commandes arrive.

## acme/api

### Commandes

- Pagination de la liste des commandes.

Court et ciblé.
"""


def test_clean_dispatch_reads_the_cloud_repo_heading():
    assert js.clean_dispatch(CLOUD_DISPATCH)[2:] == [
        "**api**",
        "",
        "*Commandes*",
        "",
        "- Pagination de la liste des commandes.",
    ]


def session(repo, start, last):
    return {"repo_full_name": repo, "startedAt": start, "lastActivityAt": last}


def test_work_repos_keep_the_owners_sessions_that_overlap_the_day():
    lo = datetime.fromisoformat("2026-11-05T04:00:00+01:00").timestamp()
    hi = lo + 86400
    sessions = [
        session("acme/api", "2026-11-04T10:00:00Z", "2026-11-05T09:00:00Z"),
        session("acme/web", "2026-11-05T10:00:00.000Z", "2026-11-05T11:00:00.000Z"),
        session("acme/old", "2026-11-01T10:00:00Z", "2026-11-04T10:00:00Z"),
        session("acme/next", "2026-11-06T10:00:00Z", "2026-11-06T11:00:00Z"),
        session("me/side", "2026-11-05T10:00:00Z", "2026-11-05T11:00:00Z"),
    ]
    assert js.work_repos(sessions, ("acme",), lo, hi) == ["acme/api", "acme/web"]


def test_work_dispatch_notes_batch_the_repos_five_by_five():
    lo = datetime.fromisoformat("2026-11-05T04:00:00+01:00").timestamp()
    repos = [f"acme/r{i}" for i in range(7)]
    calls = []

    def run(cmd):
        calls.append(cmd[-1])
        if " api " in cmd[-1]:
            return json.dumps(
                {"sessions": [session(r, "2026-11-05T10:00:00Z", None) for r in repos]}
            )
        return CLOUD_DISPATCH

    pauses = []
    notes = js.work_dispatch_notes(run, ("acme",), lo, lo + 86400, sleep=pauses.append)
    dispatches = [c for c in calls if " dispatch " in c]
    assert len(dispatches) == 2 and pauses == [js.WORK_DISPATCH_PAUSE_S]
    assert (
        "--repos gh/acme/r0,gh/acme/r1,gh/acme/r2,gh/acme/r3,gh/acme/r4 "
        in dispatches[0]
    )
    assert "ne parle que des dépôts qui ont changé" in dispatches[0]
    assert "les fonctionnalités et les tickets" in dispatches[0]
    assert notes.count("**api**") == 2 and notes[0].startswith("Une journée")
    assert js.work_dispatch_notes(run, (), lo, lo + 86400) == []


def test_work_dispatch_retries_a_rate_limited_batch():
    import subprocess

    lo = datetime.fromisoformat("2026-11-05T04:00:00+01:00").timestamp()
    tries = []

    def run(cmd):
        if " api " in cmd[-1]:
            return json.dumps(
                {"sessions": [session("acme/api", "2026-11-05T10:00:00Z", None)]}
            )
        tries.append(1)
        if len(tries) < 3:
            raise subprocess.CalledProcessError(1, cmd, stderr="status 429")
        return CLOUD_DISPATCH

    pauses = []
    notes = js.work_dispatch_notes(run, ("acme",), lo, lo + 86400, sleep=pauses.append)
    assert "**api**" in notes and len(tries) == 3 and len(pauses) == 2

    def limited(cmd):
        if " api " in cmd[-1]:
            return run(cmd)
        raise subprocess.CalledProcessError(1, cmd, stderr="status 429")

    with pytest.raises(subprocess.CalledProcessError):
        js.work_dispatch_notes(limited, ("acme",), lo, lo + 86400, sleep=pauses.append)


def test_work_dispatch_skips_a_batch_where_nothing_landed():
    import subprocess

    lo = datetime.fromisoformat("2026-11-05T04:00:00+01:00").timestamp()

    def run(cmd):
        if " api " in cmd[-1]:
            return json.dumps(
                {"sessions": [session("acme/api", "2026-11-05T10:00:00Z", None)]}
            )
        raise subprocess.CalledProcessError(
            1, cmd, stderr="status_code=404 no checkpoints for gh/acme/api"
        )

    pauses = []
    assert (
        js.work_dispatch_notes(run, ("acme",), lo, lo + 86400, sleep=pauses.append)
        == []
    )
    assert pauses == []


def test_each_session_shows_its_hours_up_to_a_count():
    from zoneinfo import ZoneInfo

    utc = ZoneInfo("UTC")
    two = ((3600, 7200), (36000, 39600))
    assert js.game_section([("A", 7200, two)], tz=utc)[1] == [
        "- **A** · 01:00-02:00, 10:00-11:00 · 2 h 00"
    ]
    four = tuple((h * 3600, h * 3600 + 600) for h in range(4))
    assert js.game_section([("A", 2400, four)], tz=utc)[1] == [
        "- **A** · 4 sessions · 40 min"
    ]


def test_dispatch_notes_fall_back_to_commit_titles_when_entire_has_nothing():
    EMPTY = "# Engineering Dispatch\n\nNo repository activity was recorded.\n"

    def run(cmd):
        if "-l" in cmd:
            return EMPTY
        return "memory: sync\nfeat: a\nfeat: a\nfix: b\n"

    seen = []

    def summarize(subjects):
        seen.append(subjects)
        return ("Deux chantiers.", ["- a", "- b"])

    notes = js.dispatch_notes(run, ["/home/x/nic-os"], 100, 200, summarize=summarize)
    assert seen == [["feat: a", "fix: b"]]
    assert notes == ["Deux chantiers.", "", "**nic-os**", "- a", "- b"]
    assert js.notes_summary(notes) == ["Deux chantiers."]


def test_dispatch_notes_without_summarizer_stay_empty():
    run = lambda cmd: "# x\n\nNothing.\n" if "-l" in cmd else "feat: a\n"
    assert js.dispatch_notes(run, ["/r"], 100, 200) == []


def test_level_up_only_above_every_earlier_level():
    def s(label, up):
        return {
            "sessionLevel": {"label": label},
            "isLevelUp": up,
            "gymLabels": {"3": "vert", "4": "bleu"},
            "topsCountsByLabel": {label: 1},
            "tops": 1,
        }

    green, again, blue = s("3", True), s("3", True), s("4", True)
    level = lambda sess, before: [
        l for l in js.climbing_section([sess], before)[1] if "Niveau" in l
    ]
    assert level(green, []) == ["- **Niveau**: vert ⬆️"]
    assert level(again, [green]) == ["- **Niveau**: vert"]  # the app flags it twice
    assert level(blue, [green, again]) == ["- **Niveau**: bleu ⬆️"]
    assert level(s("4", False), []) == ["- **Niveau**: bleu"]
