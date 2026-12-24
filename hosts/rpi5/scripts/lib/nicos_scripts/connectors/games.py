#!/usr/bin/env python3
"""
games-to-ryot: play sessions of non-Steam games -> Ryot V2 `complete` events.

`steam-to-ryot` covers games Steam owns (playtime_forever). A game added to Steam
as a shortcut (emulators, Heroic, Lutris, anything SRM adds) has no such counter,
but Steam still tracks its process: gameprocess_log.txt has an "adding PID" line
when it starts and "Remove N from running list" when it ends, on every OS. That
log is the source, so any machine running Steam works; add it to GAME_HOSTS.

Two stages, split by user (ssh keys are nsimon's, the Ryot key is ryot-connector's):

  * games-fetch    (games_fetch.py) pulls each host's log + shortcuts.vdf over ssh
                   into the inbox: $GAME_INBOX/<host>/{gameprocess_log.txt,
                   shortcuts-<n>.vdf, meta.json}.
  * games-to-ryot  (this file) reads the inbox, rebuilds every session, logs the
                   ones not yet sent.

The log is re-read whole on every run (it is ~100 KB), so there is no cursor: a
session's key is host/appid/start, and the first run is the backfill. A shortcut's
appid is 32-bit with the high bit set; Steam's own appids are ignored here.

Whose play: a machine is shared (Alfie signs her own Steam account in on the Deck),
and the log has no account. games-fetch also keeps logons.txt, the change points of
the signed-in account read from connection_log; only sessions that started under
STEAM_ID64's account are logged. A host with no logons.txt yet is held back, and a
session before its first entry is kept.

Sleep: a game left open while the machine sleeps keeps its session, so the time
between a suspend and its resume (power.txt, read from connection_log by games-fetch)
is not play time.

Name -> IGDB: a search on the shortcut's name, exact normalised match only, the
most-rated hit wins. State $STATE_DIR/games-igdb-map.json = {normalised name:
IGDB id}; "" = no match, so edit the id in by hand (a ROM hack maps to its base
game). A name logs "no IGDB match" once per run until then.

Idempotency: submissionId `game-<host>-<appid>-<start>` and a payload derived only
from the session itself, so a resend replays instead of conflicting.

Stdlib only. Environment:
  GAME_INBOX              inbox directory                 (default /var/lib/games-inbox)
  STATE_DIR               state directory                 (default /var/lib/ryot-connectors)
  MIN_SESSION_S           shortest session logged, seconds (default 120)
  STEAM_ID64              the owner's SteamID64: other accounts' sessions are dropped
  TWITCH_CLIENT_ID / TWITCH_CLIENT_SECRET   IGDB app       [required]
  RYOT_API_KEY / RYOT_URL                   as steam-to-ryot
"""

import os
import re
import struct
import sys
import time
import unicodedata
import urllib.error
import urllib.request
from dataclasses import dataclass
from datetime import datetime
from zoneinfo import ZoneInfo

from ..httpjson import http_json
from ..logs import logger
from ..secrets import env_int, env_str, missing_env
from ..state import ensure_dir, load_json, save_json
from . import steam

log = logger("games-to-ryot")

DEFAULT_INBOX = "/var/lib/games-inbox"
REQUIRED_ENV = ("RYOT_API_KEY",)
DEFAULT_TZ = "Europe/Paris"
IGDB_PAUSE_SEC = 0.3
IGDB_SEARCH_LIMIT = 10

NON_STEAM_MIN = 2**31
STEAM_ID64_BASE = 76561197960265728  # SteamID64 = this + the 32-bit account id
# A session a Steam restart cut off has no real end (an idle app left open runs to
# the restart: a Plex HTPC "session" of 20 h): its time is capped.
UNCONFIRMED_CAP_S = 2 * 3600

LINE_RE = re.compile(r"^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] (.*)$")
START_RE = re.compile(r"^AppID (\d+) adding PID ")
END_RE = re.compile(r"^Remove (-?\d+) from running list")
RESTART_RE = re.compile(r"^Client version: ")
LOGON_RE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (\d+)$")
POWER_RE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (Suspend|Resume)$")


@dataclass(frozen=True)
class Config:
    inbox: str = DEFAULT_INBOX
    state_dir: str = steam.DEFAULT_STATE_DIR
    min_session_s: int = 120
    steam_id64: str = ""
    twitch_client_id: str = ""
    twitch_client_secret: str = ""
    ryot_url: str = steam.DEFAULT_RYOT_URL
    ryot_api_key: str = ""

    @classmethod
    def from_env(cls, env=None):
        return cls(
            inbox=env_str("GAME_INBOX", DEFAULT_INBOX, env),
            state_dir=env_str("STATE_DIR", steam.DEFAULT_STATE_DIR, env),
            min_session_s=env_int("MIN_SESSION_S", 120, env),
            steam_id64=env_str("STEAM_ID64", "", env),
            twitch_client_id=env_str("TWITCH_CLIENT_ID", "", env),
            twitch_client_secret=env_str("TWITCH_CLIENT_SECRET", "", env),
            ryot_url=env_str("RYOT_URL", steam.DEFAULT_RYOT_URL, env),
            ryot_api_key=env_str("RYOT_API_KEY", "", env),
        )

    @property
    def owner(self):
        """The owner's 32-bit Steam account id, 0 when STEAM_ID64 is unset."""
        try:
            return max(0, int(self.steam_id64) - STEAM_ID64_BASE)
        except ValueError:
            return 0

    @property
    def state_file(self):
        return os.path.join(self.state_dir, "games-state.json")

    @property
    def igdb_map_file(self):
        return os.path.join(self.state_dir, "games-igdb-map.json")

    @property
    def entity_map_file(self):
        return os.path.join(self.state_dir, "games-ryot-entities.json")


# ── Steam's files ─────────────────────────────────────────────────────────────


def parse_vdf(data, pos=0):
    """Valve's binary KeyValues -> (dict, next position). Types: 0 map, 1 string,
    2 int32, 7 uint64, 8 end of map."""
    out = {}
    while pos < len(data):
        kind = data[pos]
        pos += 1
        if kind == 8:
            break
        end = data.index(b"\0", pos)
        key = data[pos:end].decode("utf-8", "replace")
        pos = end + 1
        if kind == 0:
            out[key], pos = parse_vdf(data, pos)
        elif kind == 1:
            end = data.index(b"\0", pos)
            out[key] = data[pos:end].decode("utf-8", "replace")
            pos = end + 1
        elif kind == 2:
            out[key] = struct.unpack_from("<i", data, pos)[0]
            pos += 4
        elif kind == 7:
            out[key] = struct.unpack_from("<Q", data, pos)[0]
            pos += 8
        else:
            raise ValueError(f"unknown VDF type {kind}")
    return out, pos


def shortcut_names(blobs):
    """appid (unsigned 32-bit) -> shortcut name, over every account's shortcuts.vdf."""
    names = {}
    for blob in blobs:
        try:
            root, _ = parse_vdf(blob)
        except (ValueError, IndexError, struct.error) as e:
            log(f"unreadable shortcuts.vdf: {e}")
            continue
        for entry in next(iter(root.values()), {}).values():
            if not isinstance(entry, dict):
                continue
            fields = {k.lower(): v for k, v in entry.items()}
            if isinstance(fields.get("appid"), int) and fields.get("appname"):
                names[fields["appid"] & 0xFFFFFFFF] = fields["appname"]
    return names


def shortcut_appid(raw):
    """The unsigned 32-bit shortcut id of a log appid, or None for one of Steam's
    own. Start lines print a shortcut as its 64-bit game id (appid << 32 | 0x02000000),
    "Remove" lines as the signed 32-bit appid."""
    n = int(raw)
    if n < 0:
        n &= 0xFFFFFFFF if n >= -(2**31) else 2**64 - 1
    if n >= 2**32:
        n >>= 32
    return n if n >= NON_STEAM_MIN else None


def parse_sessions(text, tz):
    """[{appid, start, end}] epoch seconds, one per start..end pair of a shortcut
    game. A session cut off by a Steam restart ends at the last line before it
    (capped at UNCONFIRMED_CAP_S); one still open at the end of the log is running
    now and left out."""
    zone = ZoneInfo(tz)
    open_, done, last = {}, [], None

    def close(appid, t, cap=None):
        start = open_.pop(appid)
        done.append({"appid": appid, "start": start, "end": min(t, start + (cap or t))})

    for line in text.splitlines():
        m = LINE_RE.match(line)
        if not m:
            continue
        t = int(
            datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S")
            .replace(tzinfo=zone)
            .timestamp()
        )
        body = m.group(2)
        if RESTART_RE.match(body) and last is not None:
            for appid in list(open_):
                close(appid, last, UNCONFIRMED_CAP_S)
        elif m2 := START_RE.match(body):
            appid = shortcut_appid(m2.group(1))
            if appid is not None:
                open_.setdefault(appid, t)
        elif m2 := END_RE.match(body):
            appid = shortcut_appid(m2.group(1))
            if appid in open_:
                close(appid, t)
        last = t
    return done


def read_stamped(path, pattern, tz):
    """[(epoch, second group)] of a file's "<local time> <value>" lines, or None if absent."""
    try:
        with open(path) as f:
            lines = f.read().splitlines()
    except OSError:
        return None
    zone = ZoneInfo(tz)
    out = []
    for line in lines:
        if m := pattern.match(line):
            when = datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S")
            out.append((int(when.replace(tzinfo=zone).timestamp()), m.group(2)))
    return sorted(out)


def read_logons(path, tz):
    """[(epoch, account id)] from games-fetch's logons.txt, or None if absent."""
    rows = read_stamped(path, LOGON_RE, tz)
    return None if rows is None else [(t, int(acct)) for t, acct in rows]


def read_sleeps(path, tz):
    """[(suspend, resume)] from games-fetch's power.txt. A suspend with no resume before
    the next suspend is dropped: its real length is unknown."""
    out, since = [], None
    for t, kind in read_stamped(path, POWER_RE, tz) or []:
        if kind == "Suspend":
            since = t
        elif since is not None:
            out.append((since, t))
            since = None
    return out


def played(s, sleeps):
    """Seconds of session `s` with the machine awake."""
    asleep = sum(max(0, min(s["end"], b) - max(s["start"], a)) for a, b in sleeps)
    return s["end"] - s["start"] - asleep


def account_at(logons, t):
    """The account signed in at epoch `t`, 0 before the first logon."""
    acct = 0
    for when, a in logons:
        if when > t:
            break
        acct = a
    return acct


def read_inbox(inbox, owner=0):
    """[{host, label, appid, name, start, end, played}] over every host in the inbox. With
    an `owner` account id, only the sessions that started while it was signed in."""
    sessions = []
    if not os.path.isdir(inbox):
        return sessions
    for host in sorted(os.listdir(inbox)):
        d = os.path.join(inbox, host)
        try:
            with open(os.path.join(d, "gameprocess_log.txt"), errors="replace") as f:
                text = f.read()
        except OSError:
            continue
        meta = load_json(os.path.join(d, "meta.json"), {})
        blobs = []
        for name in sorted(os.listdir(d)):
            if name.startswith("shortcuts-") and name.endswith(".vdf"):
                with open(os.path.join(d, name), "rb") as f:
                    blobs.append(f.read())
        names = shortcut_names(blobs)
        tz = meta.get("tz") or DEFAULT_TZ
        try:
            found = parse_sessions(text, tz)
        except KeyError:  # zoneinfo has no such zone
            tz = DEFAULT_TZ
            found = parse_sessions(text, tz)
        sleeps = read_sleeps(os.path.join(d, "power.txt"), tz)
        unnamed = {s["appid"] for s in found if s["appid"] not in names}
        for appid in sorted(unnamed):
            log(f"{host}: shortcut {appid} has no name in shortcuts.vdf")
        if owner:
            logons = read_logons(os.path.join(d, "logons.txt"), tz)
            if logons is None:
                log(f"{host}: no logons.txt yet; sessions held back")
                continue
            kept = [s for s in found if account_at(logons, s["start"]) in (0, owner)]
            if len(kept) < len(found):
                log(
                    f"{host}: {len(found) - len(kept)} session(s) of another account skipped"
                )
            found = kept
        for s in found:
            if s["appid"] in names:
                sessions.append(
                    {
                        **s,
                        "host": host,
                        "label": meta.get("label") or host,
                        "name": names[s["appid"]],
                        "played": played(s, sleeps),
                    }
                )
    return sessions


# ── IGDB ──────────────────────────────────────────────────────────────────────


def norm(name):
    """Casefolded name with accents, marks (™ ®) and punctuation removed."""
    s = unicodedata.normalize("NFKD", re.sub("[™®©]", "", name)).casefold()
    s = "".join(c for c in s if not unicodedata.combining(c))
    return re.sub(r"[^a-z0-9]+", " ", s).strip()


def pick_game(name, rows):
    """IGDB id of the most-rated row whose name equals `name`, else ""."""
    want = norm(name)
    hits = [r for r in rows if norm(r.get("name", "")) == want]
    if not hits:
        return ""
    return str(max(hits, key=lambda r: r.get("rating_count", 0))["id"])


def resolve_igdb(names, igdb_map, cfg, opener=None, sleep=time.sleep):
    """Fill igdb_map for `names` not cached yet (mutates the map)."""
    todo = sorted({n for n in names if norm(n) not in igdb_map})
    if not todo:
        return
    token = steam.get_twitch_token(cfg, opener=opener)
    headers = {
        "Client-ID": cfg.twitch_client_id,
        "Authorization": "Bearer " + token,
        "Accept": "application/json",
    }
    for name in todo:
        query = name.replace("\\", " ").replace('"', " ")
        body = (
            f'search "{query}"; fields name,rating_count; limit {IGDB_SEARCH_LIMIT};'
        ).encode()
        req = urllib.request.Request(
            "https://api.igdb.com/v4/games", data=body, headers=headers
        )
        try:
            rows = http_json(req, opener=opener)
        except urllib.error.HTTPError as e:
            log(f"{name}: IGDB search failed ({e.code}); retrying next run")
            continue
        igdb_map[norm(name)] = pick_game(name, rows)
        sleep(IGDB_PAUSE_SEC)


# ── Ryot ──────────────────────────────────────────────────────────────────────


def session_key(s):
    return f"{s['host']}:{s['appid']}:{s['start']}"


def activity_payload(entity_id, s):
    end = steam.epoch_iso(s["end"])
    return {
        "submissionId": f"game-{s['host']}-{s['appid']}-{s['start']}",
        "submittedAt": end,
        "entry": {
            "kind": "complete",
            "entityId": entity_id,
            "when": {"kind": "date", "finishedOn": end},
            "timeSpent": max(1, round(s["played"] / 60)),
            "consumedOn": s["label"],
        },
    }


def main(env=None, opener=None, sleep=time.sleep):
    cfg = Config.from_env(env)
    missing = missing_env(REQUIRED_ENV, env)
    if missing:
        log(f"FATAL: missing env: {', '.join(missing)}")
        return 1
    if not (cfg.twitch_client_id and cfg.twitch_client_secret):
        log("Twitch/IGDB creds not set; skipping")
        return 0
    ensure_dir(cfg.state_dir)
    state = load_json(cfg.state_file, {})
    sent = set(state.get("sent", []))
    todo = [
        s
        for s in read_inbox(cfg.inbox, cfg.owner)
        if s["played"] >= cfg.min_session_s and session_key(s) not in sent
    ]
    if not todo:
        return 0

    igdb_map = load_json(cfg.igdb_map_file, {})
    entity_map = load_json(cfg.entity_map_file, {})
    resolve_igdb({s["name"] for s in todo}, igdb_map, cfg, opener=opener, sleep=sleep)
    save_json(cfg.igdb_map_file, igdb_map, indent=1, sort_keys=True)

    mapped = []
    for s in todo:
        igdb_id = igdb_map.get(norm(s["name"]))
        if igdb_id:
            mapped.append({**s, "igdb_id": igdb_id})
        elif igdb_id == "":
            log(f"{s['name']}: no IGDB match; set its id in {cfg.igdb_map_file}")

    client = steam.RyotClient(cfg, opener=opener, sleep=sleep)
    failed = 0
    try:
        steam.resolve_entities(
            client,
            [{**p, "appid": p["igdb_id"]} for p in mapped],
            entity_map,
        )
    except (urllib.error.URLError, RuntimeError, KeyError) as e:
        log(f"resolving Ryot entities failed: {e}")
        failed += 1
    finally:
        save_json(cfg.entity_map_file, entity_map)

    for s in mapped:
        entity = entity_map.get(s["igdb_id"])
        if not entity:
            failed += 1
            continue
        try:
            client.log_payload(activity_payload(entity, s))
        except (urllib.error.URLError, RuntimeError, KeyError) as e:
            log(f"{s['name']}: logging failed: {e}")
            failed += 1
            continue
        mins = round(s["played"] / 60)
        log(f"{s['name']} ({s['label']}): logged {mins} min")
        sent.add(session_key(s))
        save_json(cfg.state_file, {"sent": sorted(sent)})
    log(f"done; {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
