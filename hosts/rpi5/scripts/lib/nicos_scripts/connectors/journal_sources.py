"""
Calendar and weather lines for journal-daily.

Calendars are read from Nextcloud's own tables (oc_calendarobjects, as postgres
over the socket), recurrences expanded with recurring-ical-events. PERSONAL
calendars are listed event by event. WORK calendars give the meeting count,
time and distinct people, then the meetings themselves, collapsed.

A meeting = a timed work event with at least one other (non-room) attendee
that the calendar owner did not decline. The owner is the attendee on most of
the calendar's recent events, so their address is never configured.

Weather: Open-Meteo's daily summary (free, keyless) for where the day happened.

Notes: `entire dispatch`, local over side-project checkouts (dispatch_notes),
cloud over the day's work repos (work_dispatch_notes).
"""

import base64
import json
import re
import string
from collections import Counter
from dataclasses import dataclass, replace
from datetime import date, datetime, timedelta
from urllib.parse import urlencode

from ..httpjson import get_json
from ..pg import psql_rows

# WMO weather code -> (emoji, label); Open-Meteo's `weather_code`.
WMO = {
    0: ("☀️", "Ciel dégagé"),
    1: ("🌤", "Plutôt dégagé"),
    2: ("⛅", "Partiellement nuageux"),
    3: ("☁️", "Couvert"),
    45: ("🌫", "Brouillard"),
    48: ("🌫", "Brouillard"),
    51: ("🌦", "Bruine légère"),
    53: ("🌦", "Bruine"),
    55: ("🌦", "Forte bruine"),
    56: ("🌧", "Bruine verglaçante"),
    57: ("🌧", "Bruine verglaçante"),
    61: ("🌧", "Pluie légère"),
    63: ("🌧", "Pluie"),
    65: ("🌧", "Forte pluie"),
    66: ("🌧", "Pluie verglaçante"),
    67: ("🌧", "Pluie verglaçante"),
    71: ("🌨", "Neige légère"),
    73: ("🌨", "Neige"),
    75: ("🌨", "Forte neige"),
    77: ("🌨", "Grains de neige"),
    80: ("🌦", "Averses légères"),
    81: ("🌦", "Averses"),
    82: ("⛈", "Violentes averses"),
    85: ("🌨", "Averses de neige"),
    86: ("🌨", "Averses de neige"),
    95: ("⛈", "Orage"),
    96: ("⛈", "Orage avec grêle"),
    99: ("⛈", "Orage avec grêle"),
}
ROOM_DOMAINS = ("resource.calendar.google.com", "group.calendar.google.com")


@dataclass(frozen=True)
class Event:
    title: str
    start: datetime  # aware
    end: datetime
    all_day: bool
    attendees: tuple = ()  # (email, cutype, partstat)


def _sql_list(names):
    return ", ".join("'" + n.replace("'", "''") + "'" for n in names) or "NULL"


def calendar_blobs(
    run, names, lo, hi, db="nextcloud_production", runuser="runuser", psql="psql"
):
    """Raw iCalendar objects of the named calendars/subscriptions that may
    occur in [lo, hi) (epoch s; Nextcloud's own occurrence bounds)."""
    sql = _sql_list(names)
    rows = psql_rows(
        run,
        f"""
        SELECT replace(encode(o.calendardata, 'base64'), E'\\n', '')
        FROM oc_calendarobjects o
        WHERE o.componenttype = 'VEVENT'
          AND o.deleted_at IS NULL  -- Nextcloud's trash bin keeps deleted events
          AND ((o.calendartype = 0 AND o.calendarid IN
                  (SELECT id FROM oc_calendars WHERE displayname IN ({sql}) AND deleted_at IS NULL))
            OR (o.calendartype = 1 AND o.calendarid IN
                  (SELECT id FROM oc_calendarsubscriptions WHERE displayname IN ({sql}))))
          AND coalesce(o.firstoccurence, 0) < {int(hi)}
          AND coalesce(o.lastoccurence, 9999999999) > {int(lo)}
    """,
        db,
        runuser,
        psql,
    )
    return [base64.b64decode(r[0]) for r in rows if r and r[0]]


def _attendees(ev):
    raw = ev.get("ATTENDEE")
    if raw is None:
        return ()
    out = []
    for a in raw if isinstance(raw, list) else [raw]:
        email = str(a).lower().removeprefix("mailto:").strip()
        out.append(
            (
                email,
                str(a.params.get("CUTYPE", "")).upper(),
                str(a.params.get("PARTSTAT", "")).upper(),
            )
        )
    return tuple(out)


def expand(blobs, lo_dt, hi_dt, tz):
    """Events of `blobs` overlapping [lo_dt, hi_dt), recurrences expanded,
    cancelled ones dropped, oldest first."""
    import icalendar  # lazy
    import recurring_ical_events  # lazy

    events = []
    for blob in blobs:
        try:
            cal = icalendar.Calendar.from_ical(blob)
            occurrences = recurring_ical_events.of(cal).between(lo_dt, hi_dt)
        except Exception:  # one malformed object must not hide the day
            continue
        for ev in occurrences:
            if str(ev.get("STATUS", "")).upper() == "CANCELLED":
                continue
            start = ev.decoded("DTSTART")
            end = ev.decoded("DTEND") if ev.get("DTEND") else None
            all_day = not isinstance(start, datetime)
            # The journal day ends at 04:00: it overlaps the next date's all-day events.
            if all_day and start >= hi_dt.date():
                continue
            if all_day:
                start = datetime(start.year, start.month, start.day, tzinfo=tz)
                end = (
                    datetime(end.year, end.month, end.day, tzinfo=tz)
                    if isinstance(end, date)
                    else start + timedelta(days=1)
                )
            else:
                start = start if start.tzinfo else start.replace(tzinfo=tz)
                end = (end if end.tzinfo else end.replace(tzinfo=tz)) if end else start
            events.append(
                Event(
                    str(ev.get("SUMMARY", "")).strip(),
                    start,
                    end,
                    all_day,
                    _attendees(ev),
                )
            )
    return sorted(events, key=lambda e: (not e.all_day, e.start))


def owner(events):
    """The attendee on most events: the calendar's owner."""
    seen = Counter(email for e in events for email, _, _ in set(e.attendees))
    return seen.most_common(1)[0][0] if seen else ""


def _is_room(email, cutype):
    return cutype in ("RESOURCE", "ROOM") or email.endswith(ROOM_DOMAINS)


def meetings(events, lo_dt, hi_dt, me):
    """[(start, end, event, other attendees)] clipped to the day."""
    out = []
    for e in events:
        if e.all_day:
            continue
        others = [m for m, c, _ in e.attendees if m != me and not _is_room(m, c)]
        declined = any(m == me and p == "DECLINED" for m, _, p in e.attendees)
        start, end = max(e.start, lo_dt), min(e.end, hi_dt)
        if others and not declined and end > start:
            out.append((start, end, e, others))
    return sorted(out, key=lambda m: m[0])


def untagged(title):
    """Memos turns `#word` into a tag ("Point #3", "#standup"); `\\#` stays text."""
    return re.sub(r"(?<!\\)#", r"\\#", title)


def meeting_lines(events, lo_dt, hi_dt, me, tz):
    """`- **10:00-10:30** Titre · 4 personnes`, one per meeting."""
    return [
        f"- **{s.astimezone(tz):%H:%M}-{e.astimezone(tz):%H:%M}** {untagged(ev.title) or '(sans titre)'} · "
        f"{_plural(len(set(o)), 'personne')}"
        for s, e, ev, o in meetings(events, lo_dt, hi_dt, me)
    ]


def work_summary(events, lo_dt, hi_dt, me):
    """(meetings, minutes, people) of the day, or None without meetings."""
    found = meetings(events, lo_dt, hi_dt, me)
    if not found:
        return None
    people = {o for *_, others in found for o in others}
    meetings_ = [(s, e) for s, e, *_ in found]
    minutes, cur_s, cur_e = 0, None, None
    for s, e in meetings_:  # union of the intervals: overlaps count once
        if cur_e is None or s > cur_e:
            if cur_e is not None:
                minutes += (cur_e - cur_s).total_seconds() / 60
            cur_s, cur_e = s, e
        else:
            cur_e = max(cur_e, e)
    minutes += (cur_e - cur_s).total_seconds() / 60
    return len(meetings_), round(minutes), len(people)


def dedupe(events):
    """One event per time slot when it is stored twice ("Heure de conduite"
    and "Heure de conduite — En Voiture Simone"):
    same start and end, and one title equal to or a prefix of the other; the
    fuller title wins."""
    kept = []
    for e in sorted(events, key=lambda e: -len(e.title)):
        if not any(
            k.start == e.start
            and k.end == e.end
            and k.all_day == e.all_day
            and k.title.lower().startswith(e.title.lower())
            for k in kept
        ):
            kept.append(e)
    return sorted(kept, key=lambda e: (not e.all_day, e.start))


def personal_lines(events, tz):
    """`- **Journée** Titre` / `- **19:00-21:00** Titre`, mirrors merged."""
    lines = []
    for e in dedupe(events):
        title = untagged(e.title) or "(sans titre)"
        if e.all_day:
            lines.append(f"- **Journée** {title}")
        else:
            lines.append(
                f"- **{e.start.astimezone(tz):%H:%M}-{e.end.astimezone(tz):%H:%M}** {title}"
            )
    return lines


# The forecast API serves ~85 days back, with nulls near the edge (2026-08-02
# came back empty at 86 days); older days need the archive, which lags ~5 days.
WEATHER_FORECAST_DAYS = 85
WEATHER_HOSTS = (
    "https://api.open-meteo.com/v1/forecast",
    "https://archive-api.open-meteo.com/v1/archive",
)


def weather_line(day, lat, lon, opener=None, today=None):
    """`🌧 Pluie légère · 9-14 °C · 2,1 mm`, from Open-Meteo's daily summary.
    Tries the other API when the first has no values; ValueError when neither has."""
    q = urlencode(
        {
            "latitude": f"{lat:.4f}",
            "longitude": f"{lon:.4f}",
            "daily": "weather_code,temperature_2m_max,temperature_2m_min,precipitation_sum",
            "timezone": "Europe/Paris",
            "start_date": day.isoformat(),
            "end_date": day.isoformat(),
        }
    )
    old = ((today or date.today()) - day).days > WEATHER_FORECAST_DAYS
    for host in WEATHER_HOSTS[::-1] if old else WEATHER_HOSTS:
        d = get_json(f"{host}?{q}", opener=opener)["daily"]
        lo, hi = d["temperature_2m_min"][0], d["temperature_2m_max"][0]
        if lo is not None and hi is not None:
            break
    else:
        raise ValueError(f"no weather data for {day}")
    emoji, label = WMO.get(d["weather_code"][0], ("🌡", "Météo"))
    bits = [f"{emoji} {label}", f"{round(lo)}-{round(hi)} °C"]
    rain = d["precipitation_sum"][0] or 0
    if rain >= 0.1:
        bits.append(f"{rain:.1f} mm".replace(".", ","))
    return " · ".join(bits)


@dataclass(frozen=True)
class Listen:
    title: str
    artists: str  # "A, B"; "" when Ryot has no artist
    seconds: int
    at: float = 0  # epoch s
    track: str = ""  # Spotify track id


def music_tracks(run, ids, db="ryot", runuser="runuser", psql="psql"):
    """{spotify track id: artists} from Ryot V1's metadata: V11 has artists
    only for the tracks it has finished populating (516 of 1744 on 2026-10-26)."""
    safe = [i for i in ids if i.isalnum()]  # Spotify ids are base62
    if not safe:
        return {}
    rows = psql_rows(
        run,
        f"""
        SELECT m.identifier,
               coalesce((SELECT string_agg(p.name, ', ' ORDER BY p.name)
                         FROM metadata_to_person mp JOIN person p ON p.id = mp.person_id
                         WHERE mp.metadata_id = m.id AND mp.role = 'Artist'), '')
        FROM metadata m
        WHERE m.lot = 'music' AND m.source = 'spotify'
          AND m.identifier IN ({", ".join(f"'{i}'" for i in sorted(set(safe)))})
    """,
        db,
        runuser,
        psql,
    )
    return {r[0]: r[1] for r in rows if r[1]}


def with_artists(listens, found):
    """`listens`, each one without an artist given `found[its track id]`."""
    return [
        replace(l, artists=found[l.track])
        if not l.artists and found.get(l.track)
        else l
        for l in listens
    ]


def music_listens(run, lo, hi, db="ryotv2", runuser="runuser", psql="psql"):
    """Every music play in [lo, hi) from Ryot V11, oldest first, stamped with
    Spotify's own played_at (spotify-to-ryot logs one complete per listen)."""
    rows = psql_rows(
        run,
        f"""
        SELECT e.name,
               coalesce((SELECT string_agg(p.name, ', ' ORDER BY coalesce((r.properties->>'order')::int, 0), p.name)
                         FROM relationship r JOIN entity p ON p.id = r.source_entity_id
                         WHERE r.target_entity_id = e.id AND r.relationship_schema_slug = 'person-to-music'), ''),
               coalesce((e.properties->>'duration')::int, 0),
               extract(epoch FROM ev.occurred_at), coalesce(e.external_id, '')
        FROM event ev JOIN entity e ON e.id = ev.entity_id
        WHERE e.entity_schema_slug = 'music' AND ev.event_schema_slug = 'complete'
          AND ev.occurred_at >= to_timestamp({int(lo)}) AND ev.occurred_at < to_timestamp({int(hi)})
        ORDER BY ev.occurred_at, ev.id
    """,
        db,
        runuser,
        psql,
    )
    return [Listen(r[0], r[1], int(r[2] or 0), float(r[3]), r[4]) for r in rows]


def music_section(listens, top=5, per_artist=3, streaks=None):
    """(heading suffix, lines): `31 titres · 2 h 03`, then the most played
    artists with their tracks, replays first with their count:
    `- **Lomepal** · Un peu de sang (2), Club, Trop beau`. `streaks` =
    {artist: text} appended to that artist's line."""
    by_artist = {}
    for l in listens:
        by_artist.setdefault(l.artists or "Artiste inconnu", []).append(l.title)
    ranked = sorted(
        by_artist.items(), key=lambda kv: -len(kv[1])
    )  # stable: first heard wins ties
    lines = []
    for artist, titles in ranked[:top]:
        plays = sorted(
            Counter(titles).items(), key=lambda kv: -kv[1]
        )  # replays first, then first heard
        uniq = [f"{t} ({n})" if n > 1 else t for t, n in plays]
        shown = ", ".join(uniq[:per_artist]) + (" …" if len(uniq) > per_artist else "")
        lines.append(
            f"- **{artist}** · {shown}"
            + (f" · {streaks[artist]}" if (streaks or {}).get(artist) else "")
        )
    if len(ranked) > top:
        n = len(ranked) - top
        lines.append(
            f"- *et {n} autre{'s' if n > 1 else ''} artiste{'s' if n > 1 else ''}*"
        )
    h, m = divmod(round(sum(l.seconds for l in listens) / 60), 60)
    n = len(listens)
    head = f"{n} titre{'s' if n > 1 else ''}" + (
        f" · {h} h {m:02d}" if h else f" · {m} min"
    )
    return head, lines


# Arkose hold colours (gymLabels names) -> emoji
HOLD_EMOJI = {
    "jaune": "🟡",
    "vert": "🟢",
    "bleu": "🔵",
    "rouge": "🔴",
    "noir": "⚫",
    "violet": "🟣",
    "orange": "🟠",
    "blanc": "⚪",
    "rose": "🩷",
    "marron": "🟤",
}


def climbing_sessions(path, lo, hi):
    """Arkose sessions (arkose-sync's sessions.json) started in [lo, hi), oldest first."""
    import json

    with open(path) as f:
        sessions = json.load(f).get("sessions", {}).values()
    day = [
        s
        for s in sessions
        if not s.get("isEmpty")
        and lo <= datetime.fromisoformat(s["startDate"]).timestamp() < hi
    ]
    return sorted(day, key=lambda s: s["startDate"])


def _plural(n, word, plural=None):
    return f"{n} {word if n == 1 else plural or word + 's'}"


def _level(session):
    try:
        return int((session.get("sessionLevel") or {}).get("label", ""))
    except ValueError:
        return -1


def climbing_section(sessions, before=()):
    """(heading suffix, lines), one line per category (sessions of the day
    summed — in practice one): `Arkose Chevaleret · 7 tops · 38 m`, then
    `- 🔵 **Bleu**: 2`, `- 🟢 **Vert**: 5`, `- **Retops**: 1`, `- **Niveau**: vert ⬆️`.
    ⬆️ = the app's level-up flag AND a level above every one in `before` (the
    earlier sessions): the app flags a level again after dropping back below it."""
    names, by_label = {}, {}
    for s in sessions:
        names.update(s.get("gymLabels") or {})
        for label, n in (s.get("topsCountsByLabel") or {}).items():
            by_label[label] = by_label.get(label, 0) + n
    total = lambda key: sum(s.get(key) or 0 for s in sessions)
    # one line per level, hardest (highest label) first
    lines = [
        f"- {HOLD_EMOJI.get(names.get(l, l), '🪨')} **{names.get(l, l).capitalize()}**: {by_label[l]}"
        for l in sorted(by_label, key=int, reverse=True)
    ]
    for key, title in (
        ("flashs", "Flashs"),
        ("retops", "Retops"),
        ("tried", "Non topés"),
    ):
        if total(key):
            lines.append(f"- **{title}**: {total(key)}")
    last = sessions[-1]
    level = names.get(str((last.get("sessionLevel") or {}).get("label", "")))
    if level:
        up = last.get("isLevelUp") and _level(last) > max(
            map(_level, before), default=-1
        )
        lines.append(f"- **Niveau**: {level}" + (" ⬆️" if up else ""))
    gyms = list(dict.fromkeys(s.get("gymName") or s.get("gym", "?") for s in sessions))
    head = [*gyms, _plural(total("tops"), "top")]
    if total("climbedHeight"):
        head.append(f"{total('climbedHeight')} m")
    return " · ".join(head), lines


# Arkose+ web client: settings.public.S3Path + "/boulderPicsShare/<id>.jpg" is a
# public 1200 px square of the wall with the start hold circled (2026-10-25).
ARKOSE_S3 = "https://socialboulder.s3-eu-west-1.amazonaws.com"


CLIMB_ORDER = {"flash": 0, "": 0, "retop": 1, "tried": 2}


def climbing_pictures(sessions):
    """[(url, hold colour, status)] of the day's boulders, each once: tops
    ("flash" or ""), then "retop", then "tried" (not topped); hardest colour
    first within each. A retop's `flashed` is the first send's, so ignored."""
    out, seen = [], set()
    for s in sessions:
        names = s.get("gymLabels") or {}
        kinds = [
            (b, "flash" if b.get("flashed") else "") for b in s.get("boulders") or []
        ]
        kinds += [(b, "retop") for b in s.get("retopBoulders") or []]
        kinds += [(b, "tried") for b in s.get("triedBoulders") or []]
        for b, status in kinds:
            pic = b.get("picture") or {}
            if b["_id"] in seen or not (pic.get("share") or pic.get("id")):
                continue
            seen.add(b["_id"])
            url = (
                f"{ARKOSE_S3}/boulderPicsShare/{pic['share']}.jpg"
                if pic.get("share")
                else f"{ARKOSE_S3}/800/bouldersPics/{pic['id']}.jpg"
            )
            out.append(
                (
                    CLIMB_ORDER[status],
                    -int(b.get("label") or 0),
                    url,
                    names.get(str(b.get("label")), ""),
                    status,
                )
            )
    return [
        (url, colour, status)
        for *_, url, colour, status in sorted(out, key=lambda t: t[:2])
    ]


# From the first steam-to-ryot run stamping plays when quit (10-30 04:50). Pushes
# land 0-2 min after their run time: the write time alone can't tell them apart.
STEAM_TIMED_FROM = 1793325600  # 2026-10-30 03:00 Europe/Paris
STEAM_UNTIMED_ON = "Steam (non daté)"  # steam.UNTIMED_ON


def game_plays(run, lo, hi, db="ryotv2", v1_db="ryot", runuser="runuser", psql="psql"):
    """[(epoch s, title, seconds, timed)] of the playtime played in [lo, hi).
    steam-to-ryot pushes the playtime grown since its last run at 04:50. A push
    written from STEAM_TIMED_FROM occurs when the game was quit (`timed`, epoch
    = the end of the play); the older ones occurred at the run and stand for the
    journal day before it. A play logged `consumedOn` STEAM_UNTIMED_ON (growth
    no session explains) keeps its day but not its hours. V11 holds the pushes since the switch (timeSpent
    in minutes); the V1 migration folded each game's earlier sessions into one
    event (marked by its startedOn), so the days before come from V1's seens."""
    lo, hi = int(lo), int(hi)
    rows = psql_rows(
        run,
        f"""
        SELECT extract(epoch FROM ev.occurred_at), e.name, ((ev.properties->>'timeSpent')::numeric * 60)::bigint,
               ev.created_at >= to_timestamp({STEAM_TIMED_FROM}),
               coalesce(ev.properties->>'consumedOn', '') = {_sql_list([STEAM_UNTIMED_ON])}
        FROM event ev JOIN entity e ON e.id = ev.entity_id
        WHERE e.entity_schema_slug = 'video-game' AND ev.event_schema_slug = 'complete'
          AND NOT ev.properties ? 'startedOn' AND (ev.properties->>'timeSpent')::numeric > 0
          AND ev.occurred_at >= to_timestamp({lo}) AND ev.occurred_at < to_timestamp({hi + 86400})
    """,
        db,
        runuser,
        psql,
    )
    plays = [
        (
            float(r[0]) - (0 if r[3] == "t" else 86400),
            r[1],
            int(r[2]),
            r[3] == "t" and r[4] != "t",
        )
        for r in rows
    ]
    if v1_db:
        # Keyed on started_on (the push); finished_on is when Ryot completed it,
        # which for seens completed by hand is days later.
        plays += [
            (float(r[0]) - 86400, r[1], int(r[2]), False)
            for r in psql_rows(
                run,
                f"""
            SELECT extract(epoch FROM coalesce(s.started_on, s.finished_on)), m.title, s.manual_time_spent::bigint
            FROM seen s JOIN metadata m ON m.id = s.metadata_id
            WHERE m.lot = 'video_game' AND s.manual_time_spent > 0
              AND coalesce(s.started_on, s.finished_on) >= to_timestamp({lo + 86400})
              AND coalesce(s.started_on, s.finished_on) < to_timestamp({hi + 86400})
        """,
                v1_db,
                runuser,
                psql,
            )
        ]
    return sorted(p for p in plays if lo <= p[0] < hi)


def game_sessions(plays):
    """[(title, seconds, spans or None)] per game, most played first; `spans`,
    each play's (start, end), only when every play is timed."""
    total, spans = {}, {}
    for end, title, sec, timed in plays:
        total[title] = total.get(title, 0) + sec
        spans.setdefault(title, []).append((end - sec, end) if timed else None)
    span = lambda t: None if None in spans[t] else tuple(sorted(spans[t]))
    return [
        (t, sec, span(t))
        for t, sec in sorted(total.items(), key=lambda kv: (-kv[1], kv[0]))
    ]


SESSIONS_SHOWN = 3


def _hm(seconds):
    h, m = divmod(round(seconds / 60), 60)
    return f"{h} h {m:02d}" if h else f"{m} min"


def game_section(games, streaks=None, tz=None):
    """(heading suffix, lines): `2 h 15`, then `- **Stardew Valley** · 13:05-13:54
    · 49 min` (each session's hours when known, a count past SESSIONS_SHOWN),
    plus that game's `streaks` text if any."""
    hm = lambda t: f"{datetime.fromtimestamp(t, tz):%H:%M}"

    def hours(spans):
        if not spans:
            return ""
        if len(spans) > SESSIONS_SHOWN:
            return f"{len(spans)} sessions · "
        return ", ".join(f"{hm(a)}-{hm(b)}" for a, b in spans) + " · "

    return _hm(sum(s for _, s, _ in games)), [
        f"- **{t}** · "
        + hours(spans)
        + _hm(s)
        + (f" · {streaks[t]}" if (streaks or {}).get(t) else "")
        for t, s, spans in games
    ]


@dataclass(frozen=True)
class Screen:
    at: float  # epoch s, when it ended
    kind: str  # "movie" | "show-episode"
    title: str
    show: str = ""
    season: int = 0
    episode: int = 0
    year: str = ""
    minutes: int = 0


def screen_events(run, lo, hi, db="ryotv2", runuser="runuser", psql="psql"):
    """Films and episodes finished in [lo, hi) (Plex, through plex-to-ryot), oldest first."""
    rows = psql_rows(
        run,
        f"""
        SELECT extract(epoch FROM ev.occurred_at), e.entity_schema_slug, e.name,
               coalesce((SELECT s.name FROM entity s WHERE s.entity_schema_slug = 'show'
                         AND s.external_id = e.properties->>'parentShowExternalId' LIMIT 1), ''),
               coalesce(e.properties->>'seasonNumber', '0'), coalesce(e.properties->>'episodeNumber', '0'),
               coalesce(e.properties->>'publishYear', ''), coalesce(e.properties->>'runtime', '0')
        FROM event ev JOIN entity e ON e.id = ev.entity_id
        WHERE e.entity_schema_slug IN ('movie', 'show-episode') AND ev.event_schema_slug = 'complete'
          AND ev.occurred_at >= to_timestamp({int(lo)}) AND ev.occurred_at < to_timestamp({int(hi)})
        ORDER BY ev.occurred_at, ev.id
    """,
        db,
        runuser,
        psql,
    )
    num = lambda x: int(float(x or 0))
    return [
        Screen(float(r[0]), r[1], r[2], r[3], num(r[4]), num(r[5]), r[6], num(r[7]))
        for r in rows
    ]


def _caps(name):
    """TMDB gives some shows in capitals (INVINCIBLE): `Invincible`."""
    return string.capwords(name) if name.isupper() else name


def screen_section(screens, tz):
    """(heading suffix, lines): `1 film · 2 épisodes · 2 h 30`, then
    `- **21:03** 🎬 **Amélie** (2001)` / `- **19:58** 📺 **Invincible** · S03E08 · Title`.
    A show's episodes in a row share a line: `- **19:04-19:58** 📺 **Invincible** · S03E07-E08`."""
    films = sum(s.kind == "movie" for s in screens)
    eps = len(screens) - films
    head = ([_plural(films, "film")] if films else []) + (
        [_plural(eps, "épisode")] if eps else []
    )
    if all(s.minutes for s in screens):
        head.append(_hm(60 * sum(s.minutes for s in screens)))
    runs = []
    for s in screens:
        prev = runs[-1][-1] if runs else None
        if (
            prev
            and s.kind == prev.kind == "show-episode"
            and s.show == prev.show
            and s.at - prev.at < 3 * 3600
        ):
            runs[-1].append(s)
        else:
            runs.append([s])
    hm = lambda s: f"{datetime.fromtimestamp(s.at, tz):%H:%M}"
    code = lambda s: f"S{s.season:02d}E{s.episode:02d}" if s.season or s.episode else ""
    lines = []
    for run in runs:
        first, last = run[0], run[-1]
        at = f"**{hm(first)}**" if len(run) == 1 else f"**{hm(first)}-{hm(last)}**"
        if first.kind == "movie":
            lines.append(
                f"- {at} 🎬 **{first.title}**"
                + (f" ({first.year})" if first.year else "")
            )
        elif len(run) == 1:
            lines.append(
                f"- {at} 📺 "
                + " · ".join(
                    x
                    for x in (
                        f"**{_caps(first.show or first.title)}**",
                        code(first),
                        _caps(first.title) if first.show else "",
                    )
                    if x
                )
            )
        else:
            span = code(first) + (
                f"-E{last.episode:02d}"
                if last.season == first.season
                else f"-{code(last)}"
            )
            lines.append(f"- {at} 📺 **{_caps(first.show or first.title)}** · {span}")
    return " · ".join(head), lines


ACTIVITY_METRICS = (
    "step_count",
    "distance_walking_running",
    "flights_climbed",
    "active_energy",
)


def activity_totals(run, lo, hi, db="freereps", runuser="runuser", psql="psql"):
    """{metric: total} of the iPhone's own Health samples in [lo, hi).
    Apps writing to Health are left out (Geovelo adds a ride's kcal and
    floors, already in the bike section), and each hourly sample counts once:
    since FreeReps 2.2 the same hour is stored again with client freereps_ios."""
    names = ", ".join(f"'{m}'" for m in ACTIVITY_METRICS)
    rows = psql_rows(
        run,
        f"""
        SELECT metric_name, sum(qty) FROM (
            SELECT DISTINCT ON (metric_name, time) metric_name, qty
            FROM health_metrics
            WHERE metric_name IN ({names}) AND coalesce(source, '') = ''
              AND time >= to_timestamp({int(lo)}) AND time < to_timestamp({int(hi)})
            ORDER BY metric_name, time, client NULLS LAST
        ) hourly GROUP BY metric_name
    """,
        db,
        runuser,
        psql,
    )
    return {r[0]: float(r[1] or 0) for r in rows}


def _int_fr(n):
    return f"{round(n):,}".replace(",", " ")


def activity_section(totals):
    """Heading suffix, like the bike section's: `2 970 pas · 2,2 km · 37
    étages · 128 kcal`; None without steps."""
    steps = totals.get("step_count", 0)
    if steps < 1:
        return None
    head = [f"{_int_fr(steps)} pas"]
    km = totals.get("distance_walking_running", 0) / 1000
    if km >= 0.1:
        head.append(f"{km:.1f} km".replace(".", ","))
    if totals.get("flights_climbed", 0) >= 1:
        head.append(_plural(round(totals["flights_climbed"]), "étage"))
    if totals.get("active_energy", 0) >= 1:
        head.append(f"{_int_fr(totals['active_energy'])} kcal")
    return " · ".join(head)


DISPATCH_VOICE = "concis, en français"
# The cloud dispatch reports every repo it is given, idle ones included.
# Without the opening rule, intros came out as "voici l'essentiel" filler.
# Headlines used to read "trois services déployés dans <the deploy repo>": the
# opening sentence must name features and tickets, never a repo.
WORK_DISPATCH_VOICE = (
    "concis, en français ; ouvre par une seule phrase qui nomme les fonctionnalités"
    " et les tickets (CO-123) avancés ou livrés dans la journée, jamais un dépôt ni"
    " un service, sans formule creuse (« voici l'essentiel », « sans détour »,"
    " « rien de plus ») ; ne parle que des dépôts qui ont changé, sans jamais"
    " mentionner les autres ni leur nombre ; reste générique : aucun numéro de"
    " version, tag, branche ni PR, et une mise en production se dit « déployé »"
    " sans détailler les environnements ; un dépôt qui ne fait que déployer"
    " (montées de version des services) ne se cite jamais dans l'intro : dis"
    " plutôt quelle fonctionnalité ou quel ticket part en production ; s'il n'y a"
    " que des déploiements, l'intro dit simplement ce qui part en production,"
    " sans jamais dire ce qui n'a pas avancé"
)
WORK_DISPATCH_BATCH = 5  # `entire dispatch --repos` takes at most 5
# 429 "dispatch rate limit" within about a minute of the previous one (measured).
WORK_DISPATCH_PAUSE_S = 65
WORK_DISPATCH_TRIES = 4


def clean_dispatch(md):
    """Markdown lines of an `entire dispatch`, fit for a collapsed block: no
    title, `## [owner/repo](url)` (or a cloud dispatch's bare `## owner/repo`)
    -> `**repo**`, `### Topic` -> `*Topic*`, and
    the closing paragraph after the last bullet dropped. [] when it covers no
    repo (an idle window still gets an "Aucune activité" edition)."""
    import re

    lines = md.splitlines()
    repo = re.compile(r"## \[?([\w.-]+/[\w.-]+)\]?")
    if not any(repo.match(l) for l in lines):
        return []
    out = []
    for l in lines:
        if l.startswith("# "):
            continue
        m = repo.match(l)
        if m:
            out.append(f"**{m.group(1).rsplit('/', 1)[-1]}**")
        elif l.startswith("### "):
            out.append(f"*{l[4:].strip()}*")
        else:
            out.append(l.rstrip())
    last = max(
        (i for i, l in enumerate(out) if l.lstrip().startswith("- ")),
        default=len(out) - 1,
    )
    out = out[: last + 1]
    while out and not out[0].strip():
        out.pop(0)
    return [l for i, l in enumerate(out) if l.strip() or (i and out[i - 1].strip())]


def notes_summary(notes):
    """Notes cut to each dispatch's intro paragraph, which covers all its repos
    (topics and bullets dropped); a dispatch with no intro is summed up by its
    repos' topics."""
    blocks = []  # per dispatch: [intro lines, [[repo, topics]]]
    for l in notes:
        s = l.strip()
        if not s or s.startswith("- "):
            continue
        if s.startswith("**") and s.endswith("**"):
            if not blocks:
                blocks.append([[], []])
            blocks[-1][1].append([s, []])
        elif s.startswith("*") and s.endswith("*") and blocks and blocks[-1][1]:
            blocks[-1][1][-1][1].append(s.strip("*"))
        else:
            if not blocks or blocks[-1][1]:
                blocks.append([[], []])
            blocks[-1][0].append(s)
    out = []
    for intro, repos in blocks:
        if intro:
            out.append(" ".join(intro))
        else:
            out += [f"{r} : {', '.join(t)}" for r, t in repos if t]
    return out


# entire.com stopped ingesting nic-os checkpoints (2026-11-17), so its dispatch
# comes back empty for days that have commits: `commit_notes` is the fallback.
COMMIT_NOISE = ("memory:", "Merge ", "chore(deps)", "chore(renovate)")


def commit_subjects(run, repo, lo, hi, user, runuser, git):
    """Distinct commit titles of every branch of `repo` in [lo, hi), oldest first."""
    out = run(
        [runuser, "-u", user, "--", git, "-C", repo, "log", "--all", "--no-merges",
         "--reverse", f"--since=@{int(lo)}", f"--until=@{int(hi)}", "--format=%s"]
    )  # fmt: skip
    seen = []
    for s in out.splitlines():
        s = s.strip()
        if s and not s.startswith(COMMIT_NOISE) and s not in seen:
            seen.append(s)
    return seen[:80]


def commit_notes(repo, subjects, summarize):
    """Notes in the shape of clean_dispatch from a day's commit titles; [] when
    `summarize` (titles -> (intro, bullets) or None) has nothing."""
    got = summarize(subjects) if subjects and summarize else None
    if not got:
        return []
    intro, bullets = got
    name = repo.rstrip("/").rsplit("/", 1)[-1]
    return [intro, "", f"**{name}**", *bullets]


def dispatch_notes(
    run, repos, lo, hi, user="nsimon", runuser="runuser", git="git", summarize=None
):
    """Side-project notes for [lo, hi) from `entire dispatch --local` in each repo, run
    as `user` (the agent CLI's credentials are theirs). A repo with no commit
    in the window is skipped before the agent is called; one the dispatch
    reports nothing for is summed up from its commit titles by `summarize`."""
    import shlex

    iso = lambda t: datetime.fromtimestamp(t).astimezone().isoformat(timespec="seconds")
    notes = []
    for repo in repos:
        touched = run(
            [
                runuser,
                "-u",
                user,
                "--",
                git,
                "-C",
                repo,
                "log",
                "--all",
                f"--since=@{int(lo)}",
                f"--until=@{int(hi)}",
                "--format=%h",
                "-1",
            ]
        )
        if not touched.strip():
            continue
        md = run(
            [
                runuser,
                "-l",
                user,
                "-c",
                f"cd {shlex.quote(repo)} && entire dispatch --local --all-branches "
                f"--since {iso(lo)} --until {iso(hi)} --voice {shlex.quote(DISPATCH_VOICE)}",
            ]
        )
        lines = clean_dispatch(md) or commit_notes(
            repo, commit_subjects(run, repo, lo, hi, user, runuser, git), summarize
        )
        if lines:
            notes += ([""] if notes else []) + lines
    return notes


def work_repos(sessions, owners, lo, hi):
    """Repos of `owners` that one of the user's Entire sessions touched in [lo, hi)."""

    def ts(v):
        return datetime.fromisoformat(v.replace("Z", "+00:00")).timestamp()

    return sorted(
        {
            s["repo_full_name"]
            for s in sessions
            if s.get("repo_full_name", "").split("/")[0] in owners
            and ts(s["startedAt"]) < hi
            and ts(s.get("lastActivityAt") or s["startedAt"]) >= lo
        }
    )


def work_dispatch_notes(
    run, owners, lo, hi, user="nsimon", runuser="runuser", sleep=None
):
    """Work notes for [lo, hi): a cloud `entire dispatch` of the day's work repos
    (from the user's Entire sessions), WORK_DISPATCH_BATCH repos per call. The
    cloud only sees what reached a repo's default branch, on the day it landed;
    a batch where nothing did is skipped."""
    import shlex
    import subprocess
    import time

    sleep = sleep or time.sleep

    def entire(args):
        return run([runuser, "-l", user, "-c", "entire " + shlex.join(args)])

    if not owners:
        return []
    sessions = json.loads(
        entire(["api", "--to", "cell", "/api/v1/me/sessions?timezone=Europe/Paris"])
    ).get("sessions", [])
    repos = work_repos(sessions, owners, lo, hi)
    iso = lambda t: datetime.fromtimestamp(t).astimezone().isoformat(timespec="seconds")
    notes = []
    for i in range(0, len(repos), WORK_DISPATCH_BATCH):
        batch = ",".join(f"gh/{r}" for r in repos[i : i + WORK_DISPATCH_BATCH])
        for attempt in range(WORK_DISPATCH_TRIES):
            if i or attempt:
                sleep(WORK_DISPATCH_PAUSE_S)
            try:
                md = entire(
                    [
                        "dispatch",
                        "--repos",
                        batch,
                        "--since",
                        iso(lo),
                        "--until",
                        iso(hi),
                    ]
                    + ["--voice", WORK_DISPATCH_VOICE]
                )
                break
            except subprocess.CalledProcessError as e:
                err = e.stderr or ""
                if "no checkpoints" in err:  # 404: nothing landed in the batch
                    md = ""
                    break
                if "429" not in err or attempt == WORK_DISPATCH_TRIES - 1:
                    raise
        lines = clean_dispatch(md)
        if lines:
            notes += ([""] if notes else []) + lines
    return notes
