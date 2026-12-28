#!/usr/bin/env python3
"""Tiny stats aggregation API for the homepage tiles, on 127.0.0.1:8087.

Endpoints (one per homepage tile, three stats each):
  /          — all stats
  /sure      — Sure (cash + spendable, spend + budget left, food + food left) — direct Postgres
  /wealthfolio — Wealthfolio (net worth + investments, invested + gain, 30-day return)
  /immich    — Immich (photos, videos, storage)
  /nextcloud — Nextcloud (files, contacts, storage used) — serverinfo OCS API + Postgres
  /calino    — Calino (events today, events next 7 days, tasks due) — Nextcloud CalDAV
  /beszel    — Beszel (up, triggered alerts, peak CPU temperature in 24h) — direct read-only SQLite
  /karakeep  — Karakeep (bookmarks, untagged, tags) — direct read-only SQLite
  /homeassistant — Home Assistant (last reported day, 30-day cost, heating today)
                   — recorder SQLite for the Linky statistics, /api/states for Voltalis
  /paperless — Paperless-ngx (documents, tags, pages) — direct Postgres query
  /reactiveresume — Reactive Resume (resumes, public, edited in 30 days) — direct Postgres query
  /grampsweb — Gramps Web (people, families, events) — direct read-only SQLite, summed across trees
  /vaultwarden — Vaultwarden (items, changed in 30 days, devices) — direct read-only SQLite
  /wakapi    — Wakapi (coding hours: today, 30 days, all time) — direct read-only SQLite
  /dawarich  — Dawarich (points in 7 days, trips, visits) — direct Postgres query (superuser)
  /airtrail  — AirTrail (flights, countries, hours) — direct Postgres query (superuser)
  /forgejo   — Forgejo (repositories, overdue mirrors, disk size) — direct Postgres query (superuser)
  /ryot      — Ryot (media seen, hours seen, workouts) — direct Postgres query (superuser)
  /memos     — Memos journal (days, the last day's agenda and activity) — journal-daily's
               state file, read on every request (LIVE_KEYS)
  /aperture  — Aperture (tokens/day, requests/day, cache-read share) — Prometheus /metrics
  /switch    — Death Plan Switch (status, next check-in, contacts confirmed) — its JSON files
  /pocketid  — Pocket ID (users, apps, sign-ins in 7 days) — direct read-only SQLite
  /matrix    — Cinny / Matrix bridges (bridges linked, bridged chats, messages in 7 days)
               — each bridge's Postgres (superuser)
  /blocky    — Blocky DNS (queries, share blocked, failed answers) — Prometheus /metrics,
               read on every request (LIVE_KEYS)
  /hermes    — Hermes cron jobs, every profile (active, paused, failing) — its jobs.json
  /onecli — OneCLI (keys set, errors, both in the last hour; credentials)
               — direct read-only SQLite, read on every request (LIVE_KEYS)
  /yesterday — the last journal entry: summary, key facts, streaks — journal-daily's state
  /agenda    — next events of the coming 7 days — Nextcloud CalDAV and the ics-mirror
               feeds (work), recurrences expanded, with each meeting's video link
  /listening — the last finished Spotify play — Spotify's recently-played, with the
               connector's credentials; Ryot V11 Postgres when Spotify fails
               (these three are LIVE_KEYS: the page header band)

A tile field must be able to change: a constant (users on a single-user server) or a
structural 0 (issues on a mirror-only Forgejo) says nothing. Prefer a time window or a
threshold. An alarm that reads 0 when healthy is fine.

Every tile reads from here, even where homepage has a native widget: those cannot be
rate-limited, `customapi` defaults to a 10 s refresh, and no API key has to sit in the
dashboard config.

Refreshed daily, except LIVE_KEYS. The stats are written to disk after each refresh, so
a restart keeps the last good values.

Most services here are socket-activated, so their stats come from reading the database
directly (SQLite, or Postgres as the superuser over peer auth): polling their HTTP API
would wake them.

State file: $STATE_DIRECTORY/stats.json (set by systemd StateDirectory=).
Falls back to /var/lib/homepage-stats/stats.json if not in a unit.

Every fetcher takes `(cfg, run)`: `cfg` carries the paths and `run` executes one
command, which is the seam the tests substitute.
"""

import collections
import datetime
import glob
import http.server
import json
import os
import re
import subprocess
import sys
import threading
import time
import xml.etree.ElementTree as ET
import zoneinfo
from dataclasses import dataclass

from .. import state
from ..secrets import env_int, env_str

DEFAULT_STATE_DIR = "/var/lib/homepage-stats"
REFRESH_INTERVAL = 86400  # seconds — see module docstring
RETRY_INTERVAL = 60  # seconds; one more go at a key that came back empty

# Bump whenever a fetcher changes WHICH fields it reports, or what an existing field
# MEANS: backfill_missing only fetches keys that are absent, so a stale value would
# otherwise survive until the next daily refresh. A new key alone needs no bump.
STATS_SCHEMA = 17


@dataclass(frozen=True)
class Config:
    # Binaries (overridable so a test — or another host — can point elsewhere).
    curl: str = "curl"
    sqlite: str = "sqlite3"
    psql: str = "psql"
    runuser: str = "runuser"
    systemctl: str = "systemctl"

    env_file: str = "/run/homepage-stats/env"

    # Read karakeep's SQLite directly (read-only) instead of its HTTP API: no API
    # key needed, and — crucially — it never wakes karakeep, so the socket-activated
    # idle-sleep (hosts/rpi5/knowledge/karakeep.nix) is preserved. -readonly avoids creating
    # root-owned -wal/-shm files that would break karakeep (runs as the karakeep user).
    karakeep_db: str = "/var/lib/karakeep/db.db"
    # Same direct-DB-read trick for Gramps Web (hosts/rpi5/knowledge/gramps-web.nix):
    # socket-activated, read read-only so polling never wakes it.
    gramps_trees_glob: str = "/var/lib/gramps-web/data/grampsdb/*/sqlite.db"
    # Vaultwarden and Wakapi: same direct-SQLite-read trick as Karakeep above.
    vaultwarden_db: str = "/var/lib/vaultwarden/db.sqlite3"
    wakapi_db: str = "/var/lib/wakapi/wakapi.db"
    # Beszel's PocketBase database (hosts/rpi5/platform/monitoring.nix). DynamicUser + StateDirectory
    # puts it under /var/lib/private, which is 0700 root — this service runs as root, so
    # the same read-only-SQLite trick applies. Reading it here replaces the native beszel
    # widget, which needed a superuser password in plaintext in the tile config.
    beszel_db: str = "/var/lib/private/beszel-hub/beszel_data/data.db"
    switch_dir: str = "/mnt/data/death-plan-switch"
    # ShowMyCards (hosts/rpi5/life/showmycards.nix): socket-activated, and only its HTTP API
    # wakes it, so read the SQLite file. It is 0750 showmycards; this service runs as root.
    showmycards_db: str = "/mnt/data/showmycards/database.db"
    # OpenKnowledge notes (hosts/rpi5/knowledge/open-knowledge.nix): plain markdown, counted from
    # the filesystem so the poll never touches the app.
    notes_dir: str = "/mnt/data/cloud/NOTES"
    journal_state: str = "/var/lib/journal-daily/days.json"
    # spotify-to-ryot's track id → "Artist, Artist" cache: Ryot V11 music
    # entities carry no artist (imports populate at level base only).
    spotify_artists: str = "/var/lib/ryot-connectors/spotify-artists.json"
    # spotify-to-ryot's credentials (client id/secret, refresh token with
    # user-read-recently-played): the page's last track is read from Spotify
    # itself, not from Ryot, which only catches up every 2 h.
    spotify_env_file: str = "/run/agenix/spotify-connector-env"

    # Reactive Resume's Postgres role/db (hosts/rpi5/knowledge/reactive-resume.nix, shared
    # cluster). pg_hba requires scram-sha-256 for this role, so the password comes from the
    # agenix secret reactive-resume-env uses.
    rxresume_db: str = "reactive_resume"
    rxresume_role: str = "reactive_resume"
    rxresume_pw_file: str = "/run/agenix/reactive-resume-db-password"

    # Nextcloud (hosts/rpi5/knowledge/nextcloud.nix) is the one tile left that genuinely needs
    # an HTTP API; it's always-on, so the daily poll wakes nothing.
    nextcloud_info_url: str = (
        "http://127.0.0.1:8091/ocs/v2.php/apps/serverinfo/api/v1/info?format=json"
    )
    # serverinfo has no contact count and nothing per-window, so those come from Nextcloud's
    # Postgres (superuser over peer auth, as for forgejo).
    nextcloud_db: str = "nextcloud_production"
    # Calino (hosts/rpi5/knowledge/calino.nix) stores nothing of its own — the calendars it
    # renders are Nextcloud's — so its tile reads Nextcloud's CalDAV. Same always-on
    # backend as nextcloud_info_url, and no Host header is needed: overwritecondaddr
    # matches 127.0.0.1 unconditionally, so NC builds its own hrefs regardless.
    nextcloud_dav_url: str = "http://127.0.0.1:8091/remote.php/dav"
    nextcloud_user: str = "nsimon"
    # Calino syncs its OWN settings as a VEVENT in a calendar of its own
    # (docs/CALINOSETTINGSSYNC.md). It is a real CalDAV calendar advertising VEVENT,
    # so nothing in the protocol distinguishes it from a diary — it has to be skipped
    # by name or the tile counts the app's settings blob as an appointment.
    calino_settings_uri: str = "calino-settings"
    sure_url: str = "http://127.0.0.1:13334/sure"
    # The app's own bind, not the read-only :3700 vhost — see fetch_wealthfolio.
    wealthfolio_url: str = "http://127.0.0.1:13345"
    # Cost basis is not exposed by any endpoint, only by this table. Read-only,
    # and this service runs as root so the 0700 state dir is reachable.
    wealthfolio_db: str = "/var/lib/wealthfolio/wealthfolio.db"
    immich_url: str = "http://127.0.0.1:2283"
    hass_url: str = "http://127.0.0.1:8123"
    # Home Assistant's recorder database (hosts/rpi5/home-assistant/default.nix). The
    # long-term statistics (ha-linky's hourly Enedis backfill) are not on the REST API, only
    # on the websocket one.
    hass_db: str = "/var/lib/hass/home-assistant_v2.db"

    # Aperture's Prometheus endpoint. Needs the `read_metrics` grant to nSimonFR@github
    # (hosts/rpi5/agents/aperture-sync.nix), which `admin` does not imply; 403 without it.
    # Aperture is a Tailscale service, not a unit here, so it rides `nic.externalTiles`.
    aperture_metrics_url: str = "http://ai.gate-mintaka.ts.net/metrics"

    # Pocket ID (hosts/rpi5/security/pocket-id.nix): read-only SQLite, root reads
    # past the service's own permissions like the other SQLite tiles.
    pocketid_db: str = "/var/lib/pocket-id/data/pocket-id.db"
    # One Postgres database per mautrix bridge (hosts/rpi5/messaging/bridges.nix);
    # the list comes from Nix (BRIDGE_DBS) so a new bridge joins the tile by itself.
    bridge_dbs: tuple = ()
    blocky_metrics_url: str = "http://127.0.0.1:4000/metrics"
    hermes_home: str = "/home/nsimon/.hermes"
    # ics-mirror's windowed copies of the webcal feeds Nextcloud cannot serve over
    # CalDAV (hosts/rpi5/knowledge/calino.nix): read as files, never fetched.
    agenda_feeds: tuple = ()

    state_dir: str = DEFAULT_STATE_DIR
    port: int = 8087
    refresh_interval: int = REFRESH_INTERVAL

    @classmethod
    def from_env(cls, env=None):
        def s(name, default):
            return env_str(name, default, env)

        return cls(
            curl=s("CURL_BIN", "curl"),
            sqlite=s("SQLITE_BIN", "sqlite3"),
            psql=s("PSQL_BIN", "psql"),
            runuser=s("RUNUSER_BIN", "runuser"),
            systemctl=s("SYSTEMCTL_BIN", "systemctl"),
            env_file=s("HOMEPAGE_ENV_FILE", "/run/homepage-stats/env"),
            karakeep_db=s("KARAKEEP_DB", cls.karakeep_db),
            gramps_trees_glob=s("GRAMPS_TREES_GLOB", cls.gramps_trees_glob),
            vaultwarden_db=s("VAULTWARDEN_DB", cls.vaultwarden_db),
            wakapi_db=s("WAKAPI_DB", cls.wakapi_db),
            beszel_db=s("BESZEL_DB", cls.beszel_db),
            switch_dir=s("SWITCH_DIR", cls.switch_dir),
            showmycards_db=s("SHOWMYCARDS_DB", cls.showmycards_db),
            notes_dir=s("NOTES_DIR", cls.notes_dir),
            journal_state=s("JOURNAL_STATE", cls.journal_state),
            spotify_artists=s("SPOTIFY_ARTISTS", cls.spotify_artists),
            spotify_env_file=s("SPOTIFY_ENV_FILE", cls.spotify_env_file),
            rxresume_db=s("RXRESUME_DB", cls.rxresume_db),
            rxresume_role=s("RXRESUME_ROLE", cls.rxresume_role),
            rxresume_pw_file=s("RXRESUME_PW_FILE", cls.rxresume_pw_file),
            hass_db=s("HASS_DB", cls.hass_db),
            nextcloud_info_url=s("NEXTCLOUD_INFO_URL", cls.nextcloud_info_url),
            nextcloud_db=s("NEXTCLOUD_DB", cls.nextcloud_db),
            nextcloud_dav_url=s("NEXTCLOUD_DAV_URL", cls.nextcloud_dav_url),
            nextcloud_user=s("NEXTCLOUD_USER", cls.nextcloud_user),
            aperture_metrics_url=s("APERTURE_METRICS_URL", cls.aperture_metrics_url),
            calino_settings_uri=s("CALINO_SETTINGS_URI", cls.calino_settings_uri),
            pocketid_db=s("POCKETID_DB", cls.pocketid_db),
            bridge_dbs=tuple(d for d in s("BRIDGE_DBS", "").split(",") if d),
            blocky_metrics_url=s("BLOCKY_METRICS_URL", cls.blocky_metrics_url),
            hermes_home=s("HERMES_HOME", cls.hermes_home),
            agenda_feeds=tuple(f for f in s("AGENDA_FEEDS", "").split(",") if f),
            # STATE_DIRECTORY is set by systemd StateDirectory=.
            state_dir=s("STATE_DIRECTORY", DEFAULT_STATE_DIR),
            port=env_int("HOMEPAGE_STATS_PORT", 8087, env),
            refresh_interval=env_int("REFRESH_INTERVAL", REFRESH_INTERVAL, env),
        )

    @property
    def state_file(self):
        return os.path.join(self.state_dir, "stats.json")


# Above the slowest wake of a sleeping service (Paperless: 600 s ready probe).
RUN_TIMEOUT = 660


def shell_runner(argv, env=None):
    """The production `run`: execute a command, return its stdout as text.

    A failure names the program and exit code only. CalledProcessError's message
    carries the whole argv, and several fetchers pass a credential there (`-u`,
    `-H x-api-key`, a login body) — logged and served in stats.json as the error.
    """
    try:
        return subprocess.check_output(argv, env=env, timeout=RUN_TIMEOUT).decode()
    except subprocess.CalledProcessError as e:
        raise RuntimeError(
            f"{os.path.basename(argv[0])} exited {e.returncode}"
        ) from None
    except subprocess.TimeoutExpired:
        raise RuntimeError(
            f"{os.path.basename(argv[0])} timed out after {RUN_TIMEOUT}s"
        ) from None


class Stats:
    """The published payload. Was a module-level dict plus a bare lock."""

    KEYS = (
        "sure",
        "wealthfolio",
        "immich",
        "karakeep",
        "homeassistant",
        "paperless",
        "reactiveresume",
        "grampsweb",
        "vaultwarden",
        "wakapi",
        "dawarich",
        "airtrail",
        "forgejo",
        "ryot",
        "romm",
        "memos",
        "showmycards",
        "nextcloud",
        "calino",
        "openknowledge",
        "beszel",
        "freereps",
        "aperture",
        "switch",
        "pocketid",
        "matrix",
        "blocky",
        "hermes",
        "yesterday",
        "agenda",
        "listening",
        "week",
        "onecli",
    )

    def __init__(self):
        self._lock = threading.Lock()
        self._data = {k: {} for k in self.KEYS}

    def set(self, key, value):
        with self._lock:
            self._data[key] = dict(value)

    def error(self, key, message):
        # Merged INTO the existing entry, not replacing it: a failed refresh keeps
        # serving the last good numbers and adds an `error` field beside them.
        with self._lock:
            self._data[key]["error"] = message

    def get(self, key):
        with self._lock:
            return dict(self._data[key])

    def snapshot(self):
        with self._lock:
            return {k: dict(v) for k, v in self._data.items()}

    def replace_all(self, payload):
        with self._lock:
            for k in self._data:
                self._data[k] = dict(payload.get(k, {}))

    def missing(self):
        """Keys with no usable values — empty, or carrying only an error.

        An errored key counts as missing. It used to not, and the consequence
        was a tile frozen for 24h: a fetcher that failed once (wealthfolio
        losing a race with its own service restart, say) wrote {"error": ...}
        into the cache, which is truthy, so backfill skipped it and the daily
        tick was the next attempt. Three times that needed clearing by hand.
        """
        with self._lock:
            return [k for k, v in self._data.items() if not v or set(v) == {"error"}]

    def __contains__(self, key):
        return key in self._data


def env_var(cfg, name):
    """Read a HOMEPAGE_VAR_* value out of the env file.

    Written by the homepage-stats-env oneshot (hosts/rpi5/network/homepage.nix).
    """
    with open(cfg.env_file) as f:
        for line in f:
            if name in line:
                return line.split("=", 1)[1].strip()
    raise KeyError(f"{name} not in {cfg.env_file}")


# ── helpers shared by the fetchers ────────────────────────────────────────────


def sqlite_scalar(cfg, run, db, sql):
    """One read-only scalar out of a SQLite database."""
    return run([cfg.sqlite, "-readonly", db, sql]).strip()


def sqlite_count(cfg, run, db, sql):
    return int(sqlite_scalar(cfg, run, db, sql) or 0)


def pg_superuser(cfg, run, db, sql):
    # postgres superuser via peer auth on the local Unix socket — works for
    # any DB regardless of the app's own auth (password role or, like
    # forgejo, peer-only with no password role at all). Read-only SELECTs.
    return run(
        [cfg.runuser, "-u", "postgres", "--", cfg.psql, "-d", db, "-tAc", sql]
    ).strip()


def curl_json(cfg, run, *args):
    return json.loads(run([cfg.curl, "-sf", *args]))


def curl_text(cfg, run, *args):
    """Raw body, for the one endpoint here that is not JSON — Prometheus text."""
    return run([cfg.curl, "-sf", *args])


def compact(n):
    """A large count at tile width: 865_900_000 -> "866M", 15_641 -> "15.6k".

    homepage's `number` formatter would render nine digits, wider than the tile.
    Thousands keep one decimal (requests per day range over 1–20k), millions none, and
    billions have their own tier.
    """
    n = float(n)
    if abs(n) >= 1_000_000_000:
        return f"{n / 1_000_000_000:,.2f}B"
    if abs(n) >= 1_000_000:
        return f"{n / 1_000_000:,.0f}M"
    if abs(n) >= 1_000:
        return f"{n / 1_000:,.1f}k"
    return f"{n:,.0f}"


# ── fetchers ─────────────────────────────────────────────────────────────────


def fetch_sure(cfg, run):
    """This month against its budget, spendable cash, and activity.

    Reads Postgres: Sure is socket-activated with a 600s idle timer, so an API call
    would keep Puma up for ten minutes.

    No net worth here: only the Wealthfolio tile counts the flat and the mortgage.
    """
    spend = pg_superuser(
        cfg,
        run,
        "sure_production",
        """
        SELECT COALESCE(round(sum(e.amount)::numeric, 2), 0)
        FROM entries e
        JOIN transactions t ON t.id = e.entryable_id AND e.entryable_type = 'Transaction'
        JOIN accounts a ON a.id = e.account_id
        WHERE e.date >= date_trunc('month', CURRENT_DATE)
          AND e.amount > 0 AND t.kind = 'standard' AND a.status <> 'draft'
    """,
    )
    budget = pg_superuser(
        cfg,
        run,
        "sure_production",
        """
        SELECT COALESCE(budgeted_spending, 0) FROM budgets
        WHERE start_date <= CURRENT_DATE AND end_date >= CURRENT_DATE
        ORDER BY start_date DESC LIMIT 1
    """,
    )
    # Spendable cash: depositories only, no credit cards nor investments.
    #
    # The bracketed half excludes the Livret A, which is savings. Matched on name:
    # Sure has no "savings" flag on a depository.
    cash = pg_superuser(
        cfg,
        run,
        "sure_production",
        """
        SELECT COALESCE(round(sum(balance)::numeric, 2), 0) || '|' ||
               COALESCE(round(sum(balance) FILTER (
                 WHERE name NOT ILIKE '%livret%')::numeric, 2), 0)
        FROM accounts
        WHERE accountable_type = 'Depository' AND status <> 'draft'
    """,
    )
    # The food envelope, and what has gone from it. Sure budgets on the parent
    # category and books spend against its children, so both levels count.
    food = pg_superuser(
        cfg,
        run,
        "sure_production",
        """
        WITH food AS (
          SELECT id FROM categories WHERE name = '0 - Food'
          UNION SELECT id FROM categories
                WHERE parent_id IN (SELECT id FROM categories WHERE name = '0 - Food')
        )
        SELECT COALESCE((SELECT round(bc.budgeted_spending::numeric, 2)
                         FROM budget_categories bc
                         JOIN budgets b ON b.id = bc.budget_id
                         JOIN categories c ON c.id = bc.category_id
                         WHERE c.name = '0 - Food'
                           AND b.start_date <= CURRENT_DATE AND b.end_date >= CURRENT_DATE
                         LIMIT 1), 0) || '|' ||
               COALESCE((SELECT round(sum(e.amount)::numeric, 2)
                         FROM entries e
                         JOIN transactions t ON t.id = e.entryable_id
                                            AND e.entryable_type = 'Transaction'
                         JOIN accounts a ON a.id = e.account_id
                         WHERE e.date >= date_trunc('month', CURRENT_DATE)
                           AND e.amount > 0 AND t.kind = 'standard'
                           AND a.status <> 'draft'
                           AND t.category_id IN (SELECT id FROM food)), 0)
    """,
    )
    spend_eur = round(float(spend or 0))
    budget_eur = round(float(budget or 0))
    cash_total, cash_spendable = (float(x) for x in (cash or "0|0").split("|"))
    food_budget, food_spend = (float(x) for x in (food or "0|0").split("|"))
    # What is left of the month's budget, shown in brackets beside it. Same
    # pre-formatted shape as Wealthfolio's gain, for the same reason: homepage
    # renders an additionalField adjacent to the value with no punctuation of
    # its own. The sign carries the meaning — negative is overspent.
    left = budget_eur - spend_eur
    # Every bracketed figure is folded into its value rather than carried as an
    # additionalField: homepage only renders those in `display: list`, and the
    # default block renderer drops them silently.
    return {
        "cash": f"€{cash_total:,.0f} ({eur(cash_spendable, signed=False)})",
        "spend": f"€{spend_eur:,.0f} ({eur(left)})",
        # Same shape as Spent above: what has gone, then what is left of the
        # envelope. Negative once the envelope is blown.
        "food": f"€{food_spend:,.0f} ({eur(food_budget - food_spend)})",
    }


def today():
    return datetime.date.today().isoformat()


def eur(amount, signed=True):
    """A euro amount for the bracketed half of a tile value.

    Sign leads, symbol trails ("+9,783€", "316€) — the main half of the value
    keeps the leading € it has always had; only what is in brackets is written
    the French way round. From 10k it shortens to "+10.0k€": "€26,250
    (+10,027€)" is one character too wide and wraps the tile onto two lines.
    """
    sign = ("+" if amount >= 0 else "-") if signed else ""
    if abs(amount) >= 10_000:
        return f"{sign}{abs(amount) / 1000:.1f}k€"
    return f"{sign}{abs(amount):,.0f}€"


def days_ago(n):
    return (datetime.date.today() - datetime.timedelta(days=n)).isoformat()


def pct_delta(current, baseline):
    """`current` against `baseline`, for the bracketed half of a tile value.

    A percentage of daily MEANS, because the two sides can cover a different number
    of days (Enedis leaves gaps); see fetch_homeassistant.

    An em dash when there is no baseline to divide by.
    """
    if not baseline:
        return "—"
    change = (current - baseline) / baseline * 100
    return f"{'+' if change >= 0 else '-'}{abs(change):.0f}%"


def watt_hours(wh):
    """Wh below a kilowatt-hour, kWh above it — a heater tile spans both.

    Summer idle is single-digit Wh and a winter day is five figures, so a fixed
    unit is unreadable at one end or the other whichever one is picked.
    """
    return f"{wh / 1000:,.1f} kWh" if abs(wh) >= 1000 else f"{wh:,.0f} Wh"


def fetch_wealthfolio(cfg, run):
    """Net worth and month-to-date return, from Wealthfolio's own numbers.

    The accounts are in HOLDINGS tracking mode, where cash flows are inferred from
    snapshot deltas, so the app refuses to state a gain amount
    (`summary.amountStatus` = "unavailable"). Do not derive one: a transfer out of an
    account looks like a loss. The tile shows the percentage the app computes
    (`returns.valueReturn`).

    Uses the loopback bind: /performance/summary is a POST, which the read-only nginx
    vhost on :3700 refuses.
    """
    password = env_var(cfg, "WEALTHFOLIO_PASSWORD")
    jar = os.path.join(cfg.state_dir, "wealthfolio-cookies.txt")
    # Session lives in an HttpOnly cookie; there is no bearer-token option.
    run(
        [
            cfg.curl,
            "-sf",
            "-c",
            jar,
            "-X",
            "POST",
            f"{cfg.wealthfolio_url}/api/v1/auth/login",
            "-H",
            "Content-Type: application/json",
            "-d",
            json.dumps({"password": password}),
        ]
    )

    net = json.loads(
        run(
            [
                cfg.curl,
                "-sf",
                "-b",
                jar,
                f"{cfg.wealthfolio_url}/api/v1/net-worth",
                "-H",
                "Accept: application/json",
            ]
        )
    )
    perf = json.loads(
        run(
            [
                cfg.curl,
                "-sf",
                "-b",
                jar,
                "-X",
                "POST",
                f"{cfg.wealthfolio_url}/api/v1/performance/summary",
                "-H",
                "Content-Type: application/json",
                "-d",
                json.dumps(
                    {
                        "itemType": "account",
                        "itemId": "TOTAL",
                        "filter": {"type": "all"},
                        "startDate": days_ago(30),
                        "endDate": today(),
                    }
                ),
            ]
        )
    )

    assets = float(net.get("assets", {}).get("total") or 0)
    liabilities = float(net.get("liabilities", {}).get("total") or 0)
    # What the positions cost. Not net_contribution, which is flat zero for
    # holdings-tracked accounts. Crypto Sure has no basis for counts as market value with
    # no cost, which understates this slightly. Market value comes from the same row, so
    # the gain below compares two numbers of the same date.
    #
    # The EXISTS clause is required: deleting an account in Wealthfolio does not cascade
    # to daily_account_valuation, and a bare sum counts the leftover rows of deleted
    # accounts.
    basis_row = sqlite_scalar(
        cfg,
        run,
        cfg.wealthfolio_db,
        """
        SELECT COALESCE(round(sum(CAST(v.cost_basis_base AS REAL)), 2), 0) || '|' ||
               COALESCE(round(sum(CAST(v.investment_market_value_base AS REAL)), 2), 0) || '|' ||
               COALESCE((SELECT round(sum(CAST(v2.total_value_base AS REAL)), 2)
                         FROM daily_account_valuation v2
                         WHERE EXISTS (SELECT 1 FROM accounts a WHERE a.id = v2.account_id)
                           AND v2.valuation_date = (
                             SELECT max(valuation_date) FROM daily_account_valuation
                             WHERE valuation_date <= date((SELECT max(valuation_date)
                                                           FROM daily_account_valuation), '-30 day'))), 0)
        FROM daily_account_valuation v
        WHERE EXISTS (SELECT 1 FROM accounts a WHERE a.id = v.account_id)
          AND v.valuation_date = (SELECT max(valuation_date) FROM daily_account_valuation)
    """,
    )
    invested, market_value, start_value = (
        float(x) for x in (basis_row or "0|0|0").split("|")
    )
    # A PRE-FORMATTED STRING in percentage points ("2.24"): homepage's `percent` format
    # renders 0.0224 as "0%", and `float` drops trailing zeros. The tile shows it as text
    # with a "%" suffix.
    value_return = (perf.get("returns") or {}).get("valueReturn")
    # Unrealized gain: market value minus cost basis, all-time, not 30-day. Formatted
    # here with sign and brackets, since homepage puts an additionalField next to the
    # value with no punctuation.
    gain = market_value - invested
    # The euro figure beside the percentage is that percentage applied to the portfolio
    # value 30 days ago, not a value delta minus inferred flows (see the docstring).
    if value_return is None:
        return_30d = None
    else:
        pct = float(value_return) * 100
        return_30d = f"{pct:.2f}% ({eur(float(value_return) * start_value)})"
    return {
        "net_worth": f"€{assets - liabilities:,.0f} ({eur(market_value, signed=False)})",
        "invested": f"€{invested:,.0f} ({eur(gain)})",
        "return_30d": return_30d,
    }


def fetch_immich(cfg, run):
    key = env_var(cfg, "IMMICH_KEY")
    # Hit the externally-facing port (2283) so the daily fetch goes
    # through the socket-activate proxy, wakes immich-server briefly,
    # then lets it sleep again (same pattern as fetch_sure on :13334).
    data = curl_json(
        cfg,
        run,
        f"{cfg.immich_url}/api/server/statistics",
        "-H",
        f"x-api-key: {key}",
        "-H",
        "Accept: application/json",
    )
    return {
        "photos": data.get("photos", 0),
        "videos": data.get("videos", 0),
        "usage": data.get("usage", 0),
    }


def fetch_nextcloud(cfg, run):
    # serverinfo's OCS API, authenticated with its NC-Token (hosts/rpi5/knowledge/nextcloud.nix
    # enables the "serverinfo" app for this). Basic auth as nsimon 401s.
    data = curl_json(
        cfg,
        run,
        cfg.nextcloud_info_url,
        "-H",
        f"NC-Token: {env_var(cfg, 'NEXTCLOUD_PASSWORD')}",
        "-H",
        "OCS-APIRequest: true",
    )["ocs"]["data"]
    return {
        "files": data["nextcloud"]["storage"]["num_files"],
        # oc_cards has one row per vCard, so this is contacts across every address book.
        "contacts": int(
            pg_superuser(cfg, run, cfg.nextcloud_db, "SELECT COUNT(*) FROM oc_cards;")
            or 0
        ),
        # The filecache row with an empty path is the storage root, so its `size` is that
        # storage's total. Only `home::` is the user's data; the others are appdata.
        # serverinfo has no equivalent: its `freespace` is about the disk.
        "storage": int(
            pg_superuser(
                cfg,
                run,
                cfg.nextcloud_db,
                """
            SELECT COALESCE(f.size, 0) FROM oc_filecache f
              JOIN oc_storages s ON s.numeric_id = f.storage
             WHERE f.path = '' AND s.id LIKE 'home::%';
        """,
            )
            or 0
        ),
    }


# ── Calino / CalDAV ───────────────────────────────────────────────────────────
#
# Calino (hosts/rpi5/knowledge/calino.nix) has no store of its own: its tile counts what
# is in Nextcloud's calendars, over CalDAV with server-side filters.
#
# ⚠ Do not compute "events today" from `oc_calendarobjects.firstoccurence` /
#   `lastoccurence` in Postgres: they bound the whole recurrence set, so a weekly event
#   running for years would match every day. A CalDAV `time-range` makes SabreDAV expand
#   the recurrence.
#
# Each query asks for `<d:getetag/>` only, so the count is the answer, with no iCalendar
# parsing. One request per calendar per window, ~27 a day across 11 calendars.

DAV = "{DAV:}"
CALDAV = "{urn:ietf:params:xml:ns:caldav}"

_DISCOVER_BODY = (
    '<d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">'
    "<d:prop><d:resourcetype/><c:supported-calendar-component-set/></d:prop>"
    "</d:propfind>"
)


def _event_body(start, end):
    return (
        '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">'
        "<d:prop><d:getetag/></d:prop><c:filter>"
        '<c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT">'
        f'<c:time-range start="{start}" end="{end}"/>'
        "</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>"
    )


# Pending = STATUS:NEEDS-ACTION. A VTODO with STATUS:IN-PROCESS, or with no STATUS, is not
# counted; no list has either today. A text-match cannot express OR, so widening means a
# second query unioned into `pending` below.
_TODO_PENDING_BODY = (
    '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">'
    "<d:prop><d:getetag/></d:prop><c:filter>"
    '<c:comp-filter name="VCALENDAR"><c:comp-filter name="VTODO">'
    '<c:prop-filter name="STATUS"><c:text-match>NEEDS-ACTION</c:text-match>'
    "</c:prop-filter></c:comp-filter></c:comp-filter></c:filter></c:calendar-query>"
)


def _todo_filter_body(inner):
    return (
        '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">'
        "<d:prop><d:getetag/></d:prop><c:filter>"
        '<c:comp-filter name="VCALENDAR"><c:comp-filter name="VTODO">'
        f"{inner}</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>"
    )


# "Has a date at all". A prop-filter with no children matches when the property is
# DEFINED (RFC 4791 §9.7), and it is unaffected by the time-range bug below because
# there is no time-range in these two. DURATION needs a DTSTART to mean anything, so
# DUE ∪ DTSTART is the whole of "dated".
_TODO_DUE_BODY = _todo_filter_body('<c:prop-filter name="DUE"/>')
_TODO_DTSTART_BODY = _todo_filter_body('<c:prop-filter name="DTSTART"/>')


def _todo_current_body(end):
    """VTODOs overlapping (epoch, end] — used to drop the future-dated ones.

    ⚠ This matches UNDATED VTODOs too: RFC 4791 §9.9 says a VTODO with no DTSTART, DUE
      or DURATION overlaps EVERY time range (verified live — all 11 pending items in
      `Courses`, a shopping list, match). So a time-range alone cannot answer "has a
      date that has arrived"; it has to be intersected with the two prop-filters above.
    """
    return _todo_filter_body(f'<c:time-range start="19700101T000000Z" end="{end}"/>')


def dav_xml(cfg, run, method, url, body, depth="1"):
    """One authenticated DAV request against Nextcloud, parsed as XML.

    Basic auth with the app password the Nextcloud tile holds
    (HOMEPAGE_VAR_NEXTCLOUD_PASSWORD). homepage.nix strips the CR the agenix file
    carries: with it Nextcloud answers `PasswordLoginForbidden`, not a plain 401.
    """
    out = run(
        [
            cfg.curl,
            "-sf",
            "-u",
            f"{cfg.nextcloud_user}:{env_var(cfg, 'NEXTCLOUD_PASSWORD')}",
            "-X",
            method,
            "-H",
            f"Depth: {depth}",
            "-H",
            "Content-Type: application/xml",
            "--data",
            body,
            url,
        ]
    )
    return ET.fromstring(out)


def dav_hrefs(cfg, run, url, body):
    """The href of every object a calendar-query matched. The filter does the work."""
    root = dav_xml(cfg, run, "REPORT", url, body)
    return {e.findtext(f"{DAV}href") for e in root.iter(f"{DAV}response")}


def dav_count(cfg, run, url, body):
    return len(dav_hrefs(cfg, run, url, body))


def discover_calendars(cfg, run):
    """(event calendars, task calendars) as URLs, split by supported component.

    The split halves the requests: few collections hold both kinds.

    The URLs are rebuilt from the home URL plus each href's last segment. Nextcloud
    emits hrefs under `overwritewebroot` (`/nextcloud/remote.php/dav/...`) while this
    dials the backend at `/remote.php/dav`: joining them would 404 every query.

    Two kinds of collection are dropped:

      * `subscribed` ones, the webcal subscriptions: Nextcloud does not expose their
        cached contents over DAV, so a calendar-query always answers zero objects.
      * `calino_settings_uri` — see the Config field.
    """
    home = f"{cfg.nextcloud_dav_url}/calendars/{cfg.nextcloud_user}/"
    root = dav_xml(cfg, run, "PROPFIND", home, _DISCOVER_BODY)

    events, tasks = [], []
    for resp in root.iter(f"{DAV}response"):
        href = (resp.findtext(f"{DAV}href") or "").rstrip("/")
        segment = href.rsplit("/", 1)[-1]
        # Skip the home collection itself, and anything that is not a calendar —
        # `inbox`, `outbox` and `trashbin` all answer this PROPFIND too.
        if not segment or segment == cfg.nextcloud_user:
            continue
        if segment == cfg.calino_settings_uri:
            continue
        if resp.find(f".//{CALDAV}calendar") is None:
            continue
        url = f"{home}{segment}/"
        comps = {c.get("name") for c in resp.iter(f"{CALDAV}comp")}
        # An empty set means the server declined to say; CalDAV's default is
        # "everything", so treat it as both rather than silently dropping the
        # calendar from every count.
        if not comps or "VEVENT" in comps:
            events.append(url)
        if not comps or "VTODO" in comps:
            tasks.append(url)
    return events, tasks


def fetch_calino(cfg, run, now=None):
    """Events today, events in the next 7 days, and tasks due.

    "Due" is pending (STATUS:NEEDS-ACTION) AND carrying a DUE/DTSTART AND that date
    already reached. Most pending tasks are undated list items (shopping, gifts), so
    counting every pending one says nothing.

    Windows are LOCAL days converted to UTC stamps: a UTC-midnight window would move
    late-evening events onto the wrong day. The offset comes from `now.tzinfo`, never
    from the system zone, so the tests can pin it. One offset serves all boundaries: a
    DST change inside the 7 days puts the far edge an hour out, which is accepted.
    """
    now = now or datetime.datetime.now().astimezone()

    def midnight(day):
        return datetime.datetime.combine(day, datetime.time.min, tzinfo=now.tzinfo)

    def stamp(dt):
        return dt.astimezone(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")

    today = now.date()
    start = stamp(midnight(today))
    end_today = stamp(midnight(today + datetime.timedelta(days=1)))
    end_week = stamp(midnight(today + datetime.timedelta(days=7)))

    event_cals, task_cals = discover_calendars(cfg, run)

    def tasks(url):
        """Pending AND dated AND that date has arrived, intersected HERE.

        ⚠ SabreDAV DROPS a `prop-filter` when a `time-range` sits in the same
        comp-filter, in either order: on `Reminders` (27 pending, 792 in range) the
        combined query returns 792, every COMPLETED task included.

        So each condition is its own server-side filter and the AND is an href
        intersection, cheapest first and short-circuited: an entirely undated list never
        reaches the time-range.
        """
        pending = dav_hrefs(cfg, run, url, _TODO_PENDING_BODY)
        if not pending:
            return 0
        dated = pending & (
            dav_hrefs(cfg, run, url, _TODO_DUE_BODY)
            | dav_hrefs(cfg, run, url, _TODO_DTSTART_BODY)
        )
        if not dated:
            return 0
        return len(dated & dav_hrefs(cfg, run, url, _todo_current_body(stamp(now))))

    return {
        "today": sum(
            dav_count(cfg, run, url, _event_body(start, end_today))
            for url in event_cals
        ),
        "week": sum(
            dav_count(cfg, run, url, _event_body(start, end_week)) for url in event_cals
        ),
        "tasks": sum(tasks(url) for url in task_cals),
    }


# Hottest the CPU has been in the last 24 hours, across every monitored system.
#
# $.t.cpu_thermal by name, not the object's max: rp1_adc is the I/O controller.
# type = '10m': Beszel keeps only about an hour of 1-minute samples, so '1m' would
# silently make this a 1h window. A system with no temperature gives NULL, which MAX
# skips.
BESZEL_PEAK_TEMP_SQL = """
SELECT COALESCE(ROUND(MAX(json_extract(stats, '$.t.cpu_thermal')), 1), 0)
  FROM system_stats
 WHERE type = '10m' AND created > datetime('now', '-1 day');
"""


def fetch_beszel(cfg, run):
    # Read-only direct SQLite query against Beszel's PocketBase DB. `alerts` counts what
    # fired (`triggered`), not the rules that exist. `up` reads 1 when beast sleeps,
    # which is normal.
    return {
        "up": sqlite_count(
            cfg, run, cfg.beszel_db, "SELECT COUNT(*) FROM systems WHERE status = 'up';"
        ),
        "alerts": sqlite_count(
            cfg, run, cfg.beszel_db, "SELECT COUNT(*) FROM alerts WHERE triggered = 1;"
        ),
        "peak_temp": float(
            sqlite_scalar(cfg, run, cfg.beszel_db, BESZEL_PEAK_TEMP_SQL) or 0
        ),
    }


def fetch_openknowledge(cfg, run, now=None):
    # Dot-dirs hold OpenKnowledge's config and shadow git repo; _assets holds images,
    # which count toward storage but are not docs.
    now = time.time() if now is None else now
    docs = edited = size = 0
    for dirpath, dirnames, filenames in os.walk(cfg.notes_dir):
        dirnames[:] = [d for d in dirnames if not d.startswith(".")]
        in_assets = (
            os.path.relpath(dirpath, cfg.notes_dir).split(os.sep)[0] == "_assets"
        )
        for name in filenames:
            st = os.stat(os.path.join(dirpath, name))
            size += st.st_size
            if name.endswith(".md") and not in_assets:
                docs += 1
                edited += st.st_mtime > now - 7 * 86400
    return {"docs": docs, "edited_7d": edited, "storage": size}


def fetch_karakeep(cfg, run):
    # Read-only direct SQLite query — no API key, never wakes karakeep. Untagged = what
    # the AI tagger has not reached.
    return {
        "bookmarks": sqlite_count(
            cfg, run, cfg.karakeep_db, "SELECT COUNT(*) FROM bookmarks;"
        ),
        "untagged": sqlite_count(
            cfg,
            run,
            cfg.karakeep_db,
            """
            SELECT COUNT(*) FROM bookmarks b
             WHERE NOT EXISTS (SELECT 1 FROM tagsOnBookmarks t WHERE t.bookmarkId = b.id);
        """,
        ),
        "tags": sqlite_count(
            cfg, run, cfg.karakeep_db, "SELECT COUNT(*) FROM bookmarkTags;"
        ),
    }


def fetch_paperless(cfg, run):
    # Postgres as the superuser, like fetch_sure: never wakes the socket-activated stack.
    row = pg_superuser(
        cfg,
        run,
        "paperless",
        "SELECT (SELECT COUNT(*) FROM documents_document WHERE deleted_at IS NULL),"
        " (SELECT COUNT(*) FROM documents_tag),"
        " (SELECT COALESCE(SUM(page_count),0) FROM documents_document"
        " WHERE deleted_at IS NULL);",
    )
    documents, tags, pages = (int(v) for v in row.split("|"))
    return {"documents": documents, "tags": tags, "pages": pages}


# Collection value in EUR, foil-aware. Not ShowMyCards' own total_collection_value:
# no combination of prices.{eur,usd}{,_foil} reproduces it, so its currency is unknown.
#
# The treatment CASE matters: a foil-only printing priced from prices.eur silently
# contributes 0.
SHOWMYCARDS_VALUE_SQL = """
with px as (
  select i.quantity q, i.treatment t,
         (select raw_json from cards where scryfall_id = i.scryfall_id) j
  from inventories i)
select round(coalesce(sum(q * cast(
  case t
    when 'foil'   then coalesce(json_extract(j,'$.prices.eur_foil'),   json_extract(j,'$.prices.eur'))
    when 'etched' then coalesce(json_extract(j,'$.prices.eur_etched'), json_extract(j,'$.prices.eur_foil'), json_extract(j,'$.prices.eur'))
    else json_extract(j,'$.prices.eur')
  end as real)),0),2) from px;
"""


def fetch_showmycards(cfg, run):
    # Read-only direct SQLite query, never wakes the socket-activated showmycards pair.
    #
    # `cards` is the 171k-printing Scryfall catalogue, not the collection. That is
    # `inventories`, one row per stack: cards = SUM(quantity), not COUNT(*).
    db = cfg.showmycards_db
    return {
        "cards": sqlite_count(
            cfg, run, db, "SELECT COALESCE(SUM(quantity),0) FROM inventories;"
        ),
        "decks": sqlite_count(cfg, run, db, "SELECT COUNT(*) FROM lists;"),
        "value": round(
            float(sqlite_scalar(cfg, run, db, SHOWMYCARDS_VALUE_SQL) or 0), 2
        ),
    }


def fetch_reactive_resume(cfg, run):
    def q(sql):
        with open(cfg.rxresume_pw_file) as fh:
            password = fh.read().strip()
        env = dict(os.environ, PGPASSWORD=password)
        return run(
            [
                cfg.psql,
                "-h",
                "127.0.0.1",
                "-p",
                "5432",
                "-U",
                cfg.rxresume_role,
                "-d",
                cfg.rxresume_db,
                "-tAc",
                sql,
            ],
            env=env,
        ).strip()

    # `users` was 2 and `views` was 0 — a self-hosted resume builder nobody has
    # published a public link from cannot register a view, so two of three fields
    # were fixed.
    return {
        "resumes": int(q("SELECT COUNT(*) FROM resume;") or 0),
        # An AGE, not a count-in-window: a CV is edited every few months, so no fixed
        # window fits.
        "updated": int(
            float(
                q("""
            SELECT COALESCE(EXTRACT(EPOCH FROM now() - MAX(updated_at)) / 86400, 0)
              FROM resume;
        """)
                or 0
            )
        ),
        # An alarm: nothing here is meant to be public, so 0 is the healthy reading.
        "public": int(q("SELECT COUNT(*) FROM resume WHERE is_public = true;") or 0),
    }


def fetch_gramps_web(cfg, run, find=None):
    # Multi-tree (hosts/rpi5/knowledge/gramps-web.nix tree = "*"): sum counts across every
    # tree's SQLite database rather than assuming a single tree.
    dbs = (find or glob.glob)(cfg.gramps_trees_glob)

    def sum_count(table):
        return sum(
            sqlite_count(cfg, run, db, f"SELECT COUNT(*) FROM {table};") for db in dbs
        )

    return {
        "people": sum_count("person"),
        "families": sum_count("family"),
        "events": sum_count("event"),
    }


def fetch_vaultwarden(cfg, run):
    # Read-only direct SQLite query — same trick as fetch_karakeep, never wakes vaultwarden.
    db = cfg.vaultwarden_db
    return {
        "items": sqlite_count(
            cfg, run, db, "SELECT COUNT(*) FROM ciphers WHERE deleted_at IS NULL;"
        ),
        # updated_at is bumped on any edit including a password rotation; created_at
        # rows also satisfy it, which is correct — a new credential is a change too.
        "changed_30d": sqlite_count(
            cfg,
            run,
            db,
            """
            SELECT COUNT(*) FROM ciphers
             WHERE deleted_at IS NULL AND updated_at > datetime('now', '-30 day');
        """,
        ),
        "devices": sqlite_count(cfg, run, db, "SELECT COUNT(*) FROM devices;"),
    }


def fetch_wakapi(cfg, run):
    # `durations` is wakapi's own heartbeat-coalescing table. Its `duration` column is
    # NANOSECONDS, hence /3.6e12 for hours.
    #
    # `time` is an INTEGER of epoch MILLISECONDS. Compared with a text date SQLite raises
    # nothing and is never true (integers sort before text), so 'unixepoch' is required;
    # 'localtime' makes "today" the local day.
    def hours(where=""):
        ns = sqlite_count(
            cfg,
            run,
            cfg.wakapi_db,
            f"SELECT COALESCE(SUM(duration), 0) FROM durations {where};",
        )
        return round(ns / 3.6e12, 1)

    return {
        "today": hours(
            "WHERE date(time / 1000, 'unixepoch', 'localtime') = date('now', 'localtime')"
        ),
        "last_30d": hours("WHERE time >= strftime('%s', 'now', '-30 day') * 1000"),
        "total": hours(),
    }


def fetch_dawarich(cfg, run):
    """Points over the last 7 days, then trips and visits all-time.

    The 7-day window shows whether the phone still feeds Dawarich, which an all-time
    total hides. `visits` stays all-time: too few points means no new visit, and a
    windowed 0 would look like a display bug.
    """

    def count(sql):
        return int(pg_superuser(cfg, run, "dawarich", sql) or 0)

    return {
        # `timestamp` is an integer epoch column on points, not a timestamptz.
        "points_7d": count("""
            SELECT COUNT(*) FROM points
             WHERE timestamp > EXTRACT(EPOCH FROM now()) - 7 * 86400;
        """),
        "trips": count("SELECT COUNT(*) FROM trips;"),
        "visits": count("SELECT COUNT(*) FROM visits;"),
    }


def _freereps_yesterday_total(cfg, run, metric):
    """Total of `metric` over the last COMPLETE day.

    Yesterday, not today: the daily refresh runs at an arbitrary hour, so "today" would
    be a partial day frozen for 24 hours. Not "the most recent day with data" either:
    that keeps showing an old day once the phone stops syncing, while yesterday reads 0.

    A SUM of the day's intraday buckets, over `qty`: FreeReps leaves
    avg_val/min_val/max_val NULL for cumulative metrics.

    `source = ''` is pinned: health_metrics holds two sources ("" and "FreeReps
    Backfill"), and FreeReps dedups them only in its own query layer, so a plain SUM
    would double-count overlapping days.
    """
    return float(
        pg_superuser(
            cfg,
            run,
            "freereps",
            f"""
        SELECT COALESCE(SUM(qty), 0)
          FROM health_metrics
         WHERE metric_name = '{metric}'
           AND source = ''
           AND time >= current_date - INTERVAL '1 day'
           AND time <  current_date;
    """,
        )
        or 0
    )


def _freereps_month_total(cfg, run, metric):
    """Total of `metric` so far this calendar month, today included: a running total
    simply grows through the day.

    Same `source = ''` pin and `qty` column as _freereps_yesterday_total.
    """
    return float(
        pg_superuser(
            cfg,
            run,
            "freereps",
            f"""
        SELECT COALESCE(SUM(qty), 0)
          FROM health_metrics
         WHERE metric_name = '{metric}'
           AND source = ''
           AND time >= date_trunc('month', current_date);
    """,
        )
        or 0
    )


def fetch_freereps(cfg, run):
    """Apple Health: this month's distance, yesterday's steps, latest weigh-in.

    Reads Postgres, not FreeReps' /api/v1/stats: freereps.service is socket-activated
    and a daily poll would wake it.

    Weight is the last known value, since weigh-ins are sparse. It does not pin
    `source`, unlike the two totals: the most recent row is right whichever source
    wrote it.
    """
    # No time bound on the weight lookup: the newest one can be weeks old.
    # health_metrics is small enough that TimescaleDB's missing chunk exclusion does not
    # matter once a day.
    weight = pg_superuser(
        cfg,
        run,
        "freereps",
        """
        SELECT COALESCE(ROUND(qty::numeric, 1), 0)
          FROM health_metrics
         WHERE metric_name = 'weight_body_mass'
         ORDER BY time DESC
         LIMIT 1;
    """,
    )
    # distance_walking_running is stored in METRES (the units column says "m"),
    # not kilometres: a day's 13960 alongside 18545 steps is ~0.75 m a step,
    # which is a walk, not a marathon. Reporting qty as-is would have put "13960
    # km" on the tile.
    metres = _freereps_month_total(cfg, run, "distance_walking_running")
    return {
        "km": round(metres / 1000, 1),
        "steps": int(_freereps_yesterday_total(cfg, run, "step_count")),
        "weight": float(weight or 0),
    }


def fetch_airtrail(cfg, run):
    # flight.duration is SECONDS, not minutes: the longest flight on record is
    # 42872, i.e. 11h54m. Dividing by 60 reported 7922 "hours" for 29 flights;
    # the real total is 132.
    seconds = int(
        pg_superuser(
            cfg, run, "airtrail", "SELECT COALESCE(SUM(duration),0) FROM flight;"
        )
        or 0
    )
    return {
        "flights": int(
            pg_superuser(cfg, run, "airtrail", "SELECT COUNT(*) FROM flight;") or 0
        ),
        "countries": int(
            pg_superuser(cfg, run, "airtrail", "SELECT COUNT(*) FROM visited_country;")
            or 0
        ),
        "hours": round(seconds / 3600),
    }


# Ryot V2 (hosts/rpi5/media/ryot.nix) keeps no per-day rollup. Hours = completed movies
# and episodes by runtime (minutes) plus music by track duration (seconds); games
# are left out, their Steam playtime would swamp everything else.
RYOT_MEDIA_HOURS_SQL = """
SELECT COALESCE(ROUND(SUM(CASE
         WHEN en.entity_schema_slug IN ('movie', 'show-episode')
           THEN (en.properties->>'runtime')::numeric
         WHEN en.entity_schema_slug = 'music'
           THEN (en.properties->>'duration')::numeric / 60
         ELSE 0 END)), 0)
FROM event e JOIN entity en ON en.id = e.entity_id
WHERE e.event_schema_slug = 'complete';
"""


def fetch_ryot(cfg, run):
    # Read as the postgres superuser, so the tile holds no API key. "seen" counts
    # completion events (one per episode), not the provider catalogue in `entity`.
    return {
        "seen": int(
            pg_superuser(
                cfg,
                run,
                "ryotv2",
                "SELECT COUNT(*) FROM event WHERE event_schema_slug = 'complete';",
            )
            or 0
        ),
        "hours": round(
            int(pg_superuser(cfg, run, "ryotv2", RYOT_MEDIA_HOURS_SQL) or 0) / 60
        ),
        "workouts": int(
            pg_superuser(
                cfg,
                run,
                "ryotv2",
                "SELECT COUNT(*) FROM event WHERE event_schema_slug = 'workout-completed';",
            )
            or 0
        ),
    }


def fetch_romm(cfg, run):
    # Straight from Postgres, so the tile holds no API key and never wakes RomM.
    # Hours cover every account: the library is shared.
    def total(sql):
        return int(pg_superuser(cfg, run, "romm", sql) or 0)

    return {
        "games": total("SELECT COUNT(*) FROM roms;"),
        "hours": round(
            total("SELECT COALESCE(SUM(duration_ms), 0) FROM play_sessions;")
            / 3_600_000
        ),
        "size": total(
            "SELECT COALESCE(SUM(file_size_bytes), 0) FROM rom_files"
            " WHERE NOT missing_from_fs;"
        ),
    }


def _sections(text):
    """{heading: body lines} of a journal-daily entry, keyed by its "### " line."""
    out, cur = {}, None
    for line in text.splitlines():
        if line.startswith("### "):
            cur = out.setdefault(line[4:], [])
        elif cur is not None:
            cur.append(line)
    return out


def _day_stats(text):
    """(agenda + work meetings, "🚲 12 km · 🧗 7 tops" or "-") of one entry."""
    agenda, activity = 0, []
    for head, body in _sections(text).items():
        if head.startswith("📅 Agenda"):
            agenda += sum(1 for l in body if l.startswith("- "))
        elif m := re.match(r"💼 Travail - (\d+) réunion", head):
            agenda += int(m[1])
        elif head.startswith("🚲 Vélo") and (m := re.search(r"([\d,]+) km", head)):
            activity.append(f"🚲 {round(float(m[1].replace(',', '.')))} km")
        elif head.startswith("🧗 Escalade") and (m := re.search(r"(\d+) tops?", head)):
            activity.append(f"🧗 {m[1]} tops")
    return agenda, " · ".join(activity) or "-"


def fetch_memos(cfg, run):
    # journal-daily's state (hosts/rpi5/knowledge/memos.nix) has one key per day it wrote,
    # so Memos is never asked.
    with open(cfg.journal_state) as f:
        state = json.load(f)
    days = sorted(
        k
        for k, v in state.items()
        if re.fullmatch(r"\d{4}-\d\d-\d\d", k) and isinstance(v, dict) and v.get("memo")
    )
    agenda, activity = (
        _day_stats(state[days[-1]].get("text") or "") if days else (0, "-")
    )
    return {"days": len(days), "agenda": agenda, "activity": activity}


# ── the "Aujourd'hui" band: yesterday's journal, the coming week, recent music ──


def _head_num(pattern, head):
    return m[1] if (m := re.search(pattern, head)) else None


def _yesterday_facts(sections):
    """[{kind, value, label}] in page order, from the entry's section headings."""
    heads = {h.split(" - ", 1)[0]: h for h in sections}
    facts = []
    trips = heads.get("🧭 Déplacements") or heads.get("🚲 Vélo")
    if trips and (km := _head_num(r"([\d,]+) km", trips)):
        n = _head_num(r"(\d+) trajets?", trips)
        label = f"{n} trajet{'s' if n != '1' else ''}" if n else "trajets"
        facts.append({"kind": "km", "value": f"{km} km", "label": label})
    if (h := heads.get("🎵 Musique")) and (t := _head_num(r"(\d+ h \d+|\d+ min)", h)):
        n = _head_num(r"(\d+) titres?", h)
        facts.append(
            {"kind": "music", "value": t, "label": f"{n} titres" if n else "musique"}
        )
    if (h := heads.get("🎮 Jeux")) and (t := _head_num(r"(\d+ h \d+|\d+ min)", h)):
        n = sum(1 for l in sections[h] if re.match(r"- \*\*.+?\*\*", l))
        label = f"{n} jeu{'x' if n > 1 else ''}" if n else "jeux"
        facts.append({"kind": "games", "value": t, "label": label})
    if (h := heads.get("📷 Photos")) and (n := _head_num(r"- (\d+)", h)):
        facts.append(
            {"kind": "photos", "value": n, "label": "photos" if n != "1" else "photo"}
        )
    climb = next((h for k, h in heads.items() if k.startswith("🧗 Escalade")), None)
    if climb and (n := _head_num(r"(\d+) tops?", climb)):
        facts.append({"kind": "climb", "value": f"{n} tops", "label": "escalade"})
    return facts


def _yesterday_streaks(sections):
    """ "🔥 Nᵉ jour d'affilée" lines, named after their bold subject or their section.

    The heating line also starts with 🔥 but is not a streak, hence "d'affilée".
    """
    out = []
    for head, body in sections.items():
        section = re.sub(r"^\W+", "", head.split(" - ", 1)[0]).strip()
        for line in body:
            if "🔥" not in line or "d'affilée" not in line:
                continue
            m = re.match(r"- \*\*(.+?)\*\*", line)
            text = line.split("🔥", 1)[1].strip()
            out.append({"subject": m[1] if m else section, "text": text})
    return out


def fetch_yesterday(cfg, run):
    """The last journal-daily entry: its one-line summary, key facts and streaks."""
    with open(cfg.journal_state) as f:
        state = json.load(f)
    days = sorted(
        k
        for k, v in state.items()
        if re.fullmatch(r"\d{4}-\d\d-\d\d", k) and isinstance(v, dict) and v.get("memo")
    )
    if not days:
        return {"date": None}
    entry = state[days[-1]]
    text = entry.get("text") or ""
    summary = entry.get("summary") or next(
        (l.strip("*_ ") for l in text.splitlines() if l.strip()), ""
    )
    sections = _sections(text)
    maps = _map_dir(cfg.journal_state)
    has_map = all(
        os.path.exists(os.path.join(maps, f"{days[-1]}-{t}.jpg")) for t in MAP_THEMES
    )
    dawarich = re.search(r"\]\((https?://[^)\s]+/map[^)\s]*)\)", text)
    return {
        "date": days[-1],
        "memo": entry["memo"],
        "summary": summary,
        "facts": _yesterday_facts(sections),
        "streaks": _yesterday_streaks(sections),
        "map": has_map,
        "dawarich": dawarich[1] if dawarich else None,
    }


# journal-daily writes the day's map in the page's two themes into `maps/`
# beside its state (connectors/journal_daily.py, keep_mono_maps).
MAP_THEMES = ("black", "white")
MAP_PATH = re.compile(r"/yesterday-map/(\d{4}-\d\d-\d\d)-(black|white)\.jpg")


def _map_dir(journal_state):
    return os.path.join(os.path.dirname(journal_state), "maps")


def _expand_body(start, end):
    """Events overlapping [start, end), recurrences expanded server-side (in UTC)."""
    return (
        '<c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">'
        f'<d:prop><c:calendar-data><c:expand start="{start}" end="{end}"/>'
        "</c:calendar-data></d:prop><c:filter>"
        '<c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT">'
        f'<c:time-range start="{start}" end="{end}"/>'
        "</c:comp-filter></c:comp-filter></c:filter></c:calendar-query>"
    )


def _ics_unescape(v):
    return re.sub(r"\\([\\,;nN])", lambda m: "\n" if m[1] in "nN" else m[1], v)


def _ics_time(value, params, default_tz):
    """(datetime or date, all_day) of a DTSTART/DTEND value."""
    if "VALUE=DATE" in params or re.fullmatch(r"\d{8}", value):
        return datetime.datetime.strptime(value[:8], "%Y%m%d").date(), True
    dt = datetime.datetime.strptime(value[:15], "%Y%m%dT%H%M%S")
    if value.endswith("Z"):
        return dt.replace(tzinfo=datetime.timezone.utc), False
    if m := re.search(r"TZID=([^;:]+)", params):
        try:
            return dt.replace(tzinfo=zoneinfo.ZoneInfo(m[1].strip('"'))), False
        except (zoneinfo.ZoneInfoNotFoundError, ValueError):
            pass
    return dt.replace(tzinfo=default_tz), False


# A video-call link: Google Meet's own property first, then the first Meet,
# Zoom or Teams URL in the location or the description.
MEET_RE = re.compile(
    r"https://(?:meet\.google\.com/[a-z0-9-]+|[\w.-]*zoom\.us/j/[\w?=&.-]+"
    r"|teams\.microsoft\.com/l/meetup-join/[^\s\"<>]+)"
)


def meet_link(*texts):
    for t in texts:
        if m := MEET_RE.search(t or ""):
            return m[0]
    return None


def parse_vevents(ics, default_tz):
    """[{title, start, end, all_day}] of every non-cancelled VEVENT in `ics`."""
    lines = re.sub(r"\r?\n[ \t]", "", ics).splitlines()
    out, cur = [], None
    for line in lines:
        if line == "BEGIN:VEVENT":
            cur = {}
        elif line == "END:VEVENT" and cur is not None:
            if cur.get("DTSTART") and cur.get("STATUS", ("", ""))[1] != "CANCELLED":
                start, all_day = _ics_time(*cur["DTSTART"][::-1], default_tz)
                if "DTEND" in cur:
                    end = _ics_time(*cur["DTEND"][::-1], default_tz)[0]
                else:
                    end = start + datetime.timedelta(days=1 if all_day else 0)
                out.append(
                    {
                        "title": _ics_unescape(cur.get("SUMMARY", ("", ""))[1]).strip(),
                        "start": start,
                        "end": end,
                        "all_day": all_day,
                        "meet": meet_link(
                            *(
                                _ics_unescape(cur.get(k, ("", ""))[1])
                                for k in (
                                    "X-GOOGLE-CONFERENCE",
                                    "LOCATION",
                                    "DESCRIPTION",
                                )
                            )
                        ),
                    }
                )
            cur = None
        elif cur is not None and (m := re.match(r"([A-Z-]+)((?:;[^:]*)?):(.*)", line)):
            cur.setdefault(m[1], (m[2], m[3]))
    return out


def fetch_agenda(cfg, run, now=None, limit=6):
    """The next events of the coming 7 days, ongoing ones included.

    Same calendars as fetch_calino (webcal subscriptions are not readable over
    DAV). Times go out as ISO-8601 with an offset; all-day events as a date.
    """
    now = now or datetime.datetime.now().astimezone()
    tz = now.tzinfo
    horizon = datetime.datetime.combine(
        now.date() + datetime.timedelta(days=7), datetime.time.min, tzinfo=tz
    )

    def stamp(dt):
        return dt.astimezone(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")

    events = []
    for url in discover_calendars(cfg, run)[0]:
        root = dav_xml(
            cfg, run, "REPORT", url, _expand_body(stamp(now), stamp(horizon))
        )
        for data in root.iter(f"{CALDAV}calendar-data"):
            events += parse_vevents(data.text or "", tz)
    for path in cfg.agenda_feeds:
        try:
            events += feed_events(path, now, horizon, tz)
        except OSError:  # a missing feed must not hide the personal calendars
            continue

    def key(e):
        s = e["start"]
        if e["all_day"]:
            s = datetime.datetime.combine(s, datetime.time.min, tzinfo=tz)
        return s.astimezone(datetime.timezone.utc)

    out = []
    for e in sorted(events, key=key):
        end = e["end"]
        if e["all_day"]:
            if end <= now.date():
                continue
        elif end <= now:
            continue
        local = (lambda d: d) if e["all_day"] else (lambda d: d.astimezone(tz))
        out.append(
            {
                "title": e["title"],
                "start": local(e["start"]).isoformat(),
                "end": local(end).isoformat(),
                "all_day": e["all_day"],
                **({"meet": e["meet"]} if e.get("meet") else {}),
            }
        )
    return {"events": out[:limit]}


_feed_cache = {}  # path -> (mtime, parsed icalendar.Calendar)


def feed_events(path, start, end, tz):
    """Events of an ICS file overlapping [start, end), recurrences expanded, in
    parse_vevents' shape. Cancelled events and the ones the calendar's owner (the
    attendee on most events) declined are dropped. The parse is kept until the
    file changes: a work feed is several hundred kB and the key is re-read every
    few minutes."""
    import icalendar  # lazy
    import recurring_ical_events  # lazy

    def who(a):
        return str(a).lower().removeprefix("mailto:")

    def attendees(ev):
        raw = ev.get("ATTENDEE")
        return [] if raw is None else raw if isinstance(raw, list) else [raw]

    mtime = os.stat(path).st_mtime
    hit = _feed_cache.get(path)
    if not hit or hit[0] != mtime:
        with open(path, "rb") as f:
            cal = icalendar.Calendar.from_ical(f.read())
        seen = collections.Counter(
            who(a) for ev in cal.walk("VEVENT") for a in attendees(ev)
        )
        hit = (mtime, cal, seen.most_common(1)[0][0] if seen else "")
        _feed_cache[path] = hit
    _, cal, owner = hit

    out = []
    for ev in recurring_ical_events.of(cal).between(start, end):
        if str(ev.get("STATUS", "")).upper() == "CANCELLED":
            continue
        if any(
            who(a) == owner and str(a.params.get("PARTSTAT", "")).upper() == "DECLINED"
            for a in attendees(ev)
        ):
            continue
        s = ev.decoded("DTSTART")
        e = ev.decoded("DTEND") if ev.get("DTEND") else None
        all_day = not isinstance(s, datetime.datetime)
        if all_day:
            e = e if isinstance(e, datetime.date) else s + datetime.timedelta(days=1)
        else:
            s = s if s.tzinfo else s.replace(tzinfo=tz)
            e = (e if e.tzinfo else e.replace(tzinfo=tz)) if e else s
        out.append(
            {
                "title": str(ev.get("SUMMARY", "")).strip(),
                "start": s,
                "end": e,
                "all_day": all_day,
                "meet": meet_link(
                    *(
                        str(ev.get(k, ""))
                        for k in ("X-GOOGLE-CONFERENCE", "LOCATION", "DESCRIPTION")
                    )
                ),
            }
        )
    return out


# The last plays spotify-to-ryot logged (every 2 h), newest first. One JSON row
# so a "|" in a title cannot split the line. images[1] is Spotify's 300 px cover.
LISTENING_SQL = """
SELECT coalesce(json_agg(t), '[]') FROM (
  SELECT e.name AS title, coalesce(e.external_id, '') AS track,
         extract(epoch FROM ev.occurred_at)::bigint AS at,
         coalesce(e.properties->'images'->1->>'url', e.properties->'images'->0->>'url', '') AS cover,
         coalesce(e.properties->>'sourceUrl', '') AS url
    FROM event ev JOIN entity e ON e.id = ev.entity_id
   WHERE e.entity_schema_slug = 'music' AND ev.event_schema_slug = 'complete'
   ORDER BY ev.occurred_at DESC, ev.id DESC
   LIMIT {limit}
) t;
"""


_spotify_token = {"value": None, "until": 0.0}


def spotify_last(cfg, opener=None, clock=time.monotonic):
    """The last finished play, straight from Spotify, or None when it lists none.

    The access token is kept until shortly before its hour is up, so a page
    refresh costs one recently-played call, not a token refresh too.
    """
    from ..connectors import spotify as sp  # lazy: pulls the Ryot client in
    from ..httpjson import get_json

    if not _spotify_token["value"] or clock() >= _spotify_token["until"]:
        env = {}
        with open(cfg.spotify_env_file) as f:
            for line in f:
                k, sep, v = line.strip().partition("=")
                if sep:
                    env[k] = v.strip().strip("'\"")
        _spotify_token["value"] = sp.get_access_token(
            sp.Config.from_env(env), opener=opener
        )
        _spotify_token["until"] = clock() + 50 * 60
    items = get_json(
        "https://api.spotify.com/v1/me/player/recently-played?limit=1",
        headers={"Authorization": "Bearer " + _spotify_token["value"]},
        opener=opener,
    ).get("items", [])
    if not items:
        return None
    t = items[0]["track"]
    images = (t.get("album") or {}).get("images") or []
    at = datetime.datetime.fromisoformat(items[0]["played_at"].replace("Z", "+00:00"))
    return {
        "title": t.get("name", ""),
        "artists": sp.track_artists(t),
        "at": int(at.timestamp()),
        "cover": (images[1] if len(images) > 1 else images[0])["url"] if images else "",
        "url": (t.get("external_urls") or {}).get("spotify", ""),
    }


def fetch_listening(cfg, run, opener=None):
    """The last finished Spotify play. Spotify first (a minute behind); Ryot's
    copy (up to 2 h behind) when Spotify cannot be reached."""
    try:
        last = spotify_last(cfg, opener=opener)
        return {"tracks": [last] if last else [], "source": "spotify"}
    except Exception:  # noqa: BLE001 — any Spotify failure falls back to Ryot
        _spotify_token["value"] = None
    rows = json.loads(
        pg_superuser(cfg, run, "ryotv2", LISTENING_SQL.format(limit=1)) or "[]"
    )
    try:
        with open(cfg.spotify_artists) as f:
            artists = json.load(f)
    except FileNotFoundError:
        artists = {}
    return {
        "tracks": [
            {
                "title": r["title"],
                "artists": artists.get(r["track"], ""),
                "at": r["at"],
                "cover": r["cover"],
                "url": r["url"],
            }
            for r in rows
        ],
        "source": "ryot",
    }


_PROM_LINE = re.compile(
    r"^(?P<name>[a-z_]+)(?:\{(?P<labels>[^}]*)\})?\s+(?P<value>\S+)$"
)

# The four token kinds Aperture persists. Its own /metrics HELP text says to add
# them for a total, so that is what this does rather than reading
# aperture_llm_tokens_total{type="input"} — that one already folds cache_read into
# input, and summing the two families would double-count 817M cached tokens.
_TOKEN_TYPES = ("input", "cache_read", "output", "reasoning")

# Below this, do not recompute the rate or move the baseline. The normal elapsed time is
# ~24h; a much shorter gap means a restart re-fetched, and a few minutes' delta gives a
# wild per-day figure.
APERTURE_MIN_ELAPSED = 6 * 3600


def parse_prometheus(text):
    """-> {metric_name: {frozenset_of_label_pairs: float}} for the lines we need.

    A deliberately small parser, not a Prometheus client: this reads four counters
    out of a 934-line exposition and has no business handling histograms, exemplars
    or `# TYPE` semantics. Comment lines start with '#' and are skipped.
    """
    out = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = _PROM_LINE.match(line)
        if not m:
            continue
        labels = {}
        for pair in (m.group("labels") or "").split(","):
            if "=" in pair:
                k, v = pair.split("=", 1)
                labels[k.strip()] = v.strip().strip('"')
        try:
            value = float(m.group("value"))
        except ValueError:
            continue
        out.setdefault(m.group("name"), []).append((labels, value))
    return out


def _prom_sum(metrics, name, label=None, values=None):
    """Total of `name`, optionally only the series whose `label` is in `values`."""
    total = 0.0
    for labels, value in metrics.get(name, []):
        if values is not None and labels.get(label) not in values:
            continue
        total += value
    return total


def fetch_aperture(cfg, run, now=None, state_path=None):
    """Token and request throughput, plus the cache-read share of input.

    Aperture's counters are monotonic and all-time, so the first two fields are rates
    differenced against the previous reading. That baseline lives in its own file next
    to stats.json, which is the served payload.

    The value carries its own unit: until two readings are a few hours apart each field
    falls back to the all-time total ("913M total"), then shows a rate ("65M/day"). No
    lifetime average: aperture_instance_start_time_seconds is the last restart, not the
    first day, and would overstate the rate several-fold.

    The third field, cache_read over total input, is the prompt-cache hit rate (~95%).
    """
    now = now or time.time()
    state_path = state_path or os.path.join(cfg.state_dir, "aperture-counters.json")

    metrics = parse_prometheus(curl_text(cfg, run, cfg.aperture_metrics_url))
    tokens = _prom_sum(
        metrics, "aperture_generations_tokens_total", label="type", values=_TOKEN_TYPES
    )
    requests = _prom_sum(metrics, "aperture_captured_requests_total")
    cache_read = _prom_sum(
        metrics,
        "aperture_generations_tokens_total",
        label="type",
        values=("cache_read",),
    )
    # llm_tokens_total{input} includes cache reads, which is the denominator wanted here.
    # Falling back to the summed total avoids a division by zero.
    billed_input = (
        _prom_sum(metrics, "aperture_llm_tokens_total", label="type", values=("input",))
        or tokens
    )

    prev = state.load_json(state_path, {})
    elapsed = now - prev.get("at", 0)
    # A counter that went BACKWARDS means the instance was replaced or its durable
    # keyvalue counters were reset. There is no meaningful delta across that, so
    # treat it as a first reading rather than rendering a negative rate.
    reset = tokens < prev.get("tokens", 0) or requests < prev.get("requests", 0)

    if prev and not reset and elapsed >= APERTURE_MIN_ELAPSED:
        days = elapsed / 86400
        rates = {
            "tokens_per_day": (tokens - prev["tokens"]) / days,
            "requests_per_day": (requests - prev["requests"]) / days,
        }
        state.save_json(
            state_path, {"at": now, "tokens": tokens, "requests": requests, **rates}
        )
    elif prev and not reset:
        # Too soon to re-measure: keep both the baseline and the last known rate.
        rates = {k: prev.get(k) for k in ("tokens_per_day", "requests_per_day")}
    else:
        # First reading ever, or after a reset: record the baseline. No rate is
        # knowable yet, so both fields fall back to the all-time total below.
        rates = {"tokens_per_day": None, "requests_per_day": None}
        state.save_json(state_path, {"at": now, "tokens": tokens, "requests": requests})

    def throughput(key, total):
        """The rate if one exists, else the all-time total, each tagged as such."""
        value = rates.get(key)
        if value is None:
            return f"{compact(total)} total"
        return f"{compact(value)}/day"

    return {
        "tokens": throughput("tokens_per_day", tokens),
        "requests": throughput("requests_per_day", requests),
        # An em dash here and NOT a 0: this one is a ratio, so an instance that has
        # served nothing has no hit rate to report rather than a hit rate of zero.
        "cached": f"{cache_read / billed_input * 100:.0f}%" if billed_input else "—",
    }


def fetch_forgejo(cfg, run):
    """Repositories, overdue mirrors, and bytes on disk.

    This instance exists for mirroring, so the useful figure is how many mirrors have
    stopped syncing: 0 when healthy.
    """

    def count(sql):
        return int(pg_superuser(cfg, run, "forgejo", sql) or 0)

    return {
        "repositories": count("SELECT COUNT(*) FROM repository;"),
        # Not synced in 48 hours: one missed nightly update_mirrors run (03:30) plus slack.
        # Not `next_update_unix`: mirrors carry an 8 h interval, so every one is "overdue" by
        # mid-afternoon. Compared in SQL against the database's own clock.
        "stale_mirrors": count("""
            SELECT COUNT(*) FROM mirror
             WHERE updated_unix < EXTRACT(EPOCH FROM now() - interval '48 hours');
        """),
        # repository.size is the git directory in bytes, already maintained by
        # Forgejo — no du walk over /var/lib/forgejo needed.
        "size": count("SELECT COALESCE(SUM(size), 0) FROM repository;"),
    }


# Complete local days of an ha-linky statistic, newest first. 23 rather than 24 because a
# DST day is 23 or 25 hours long; the HAVING drops PARTIAL days, including today and the
# tail (Enedis publishes about two days behind).
#
# `state` is the per-hour increment here, so summing it matches the meter. That is not true
# of the Voltalis sensors, whose `state` is a running daily counter: those are read live
# from /api/states below.
_LINKY_DAYS = """
    SELECT date(s.start_ts, 'unixepoch', 'localtime') AS day, SUM(s.state) AS v
    FROM statistics s JOIN statistics_meta m ON m.id = s.metadata_id
    WHERE m.statistic_id LIKE 'linky:%' AND m.unit_of_measurement = '{unit}'
    GROUP BY day HAVING COUNT(*) >= 23
"""

# Last reported day, and the mean of the seven before it.
LINKY_DAY_SQL = f"""
WITH d AS ({_LINKY_DAYS.format(unit="Wh")} ORDER BY day DESC LIMIT 8)
SELECT COALESCE((SELECT v FROM d ORDER BY day DESC LIMIT 1), 0) || '|' ||
       COALESCE((SELECT AVG(v) FROM (SELECT v FROM d ORDER BY day DESC LIMIT 7 OFFSET 1)), 0);
"""

# Rolling 30 days of cost against the 30 before it: total, then both daily means.
# A rolling window rather than month-to-date because the meter's two-day lag makes
# the first days of a month report nothing at all, and "0 EUR" is a worse lie than
# a window that straddles the boundary.
LINKY_COST_SQL = f"""
WITH c AS ({_LINKY_DAYS.format(unit="€")})
SELECT COALESCE(SUM(CASE WHEN day > date('now','localtime','-30 day') THEN v END), 0) || '|' ||
       COALESCE(AVG(CASE WHEN day > date('now','localtime','-30 day') THEN v END), 0) || '|' ||
       COALESCE(AVG(CASE WHEN day > date('now','localtime','-60 day')
                          AND day <= date('now','localtime','-30 day') THEN v END), 0)
FROM c;
"""


def _floats(scalar, n):
    """Split a pipe-joined SQL row into n floats, tolerating an empty result."""
    parts = (scalar or "").split("|")
    return [float(parts[i] or 0) if i < len(parts) else 0.0 for i in range(n)]


def fetch_homeassistant(cfg, run):
    """Electricity, each figure against something to compare it with.

    Two sources: long-term statistics live only in the recorder database (or the
    WEBSOCKET API), while the Voltalis daily counters are live states whose statistics
    rows cannot be summed — see _LINKY_DAYS.
    """
    day_wh, day_mean = _floats(sqlite_scalar(cfg, run, cfg.hass_db, LINKY_DAY_SQL), 2)
    cost, cost_mean, prev_mean = _floats(
        sqlite_scalar(cfg, run, cfg.hass_db, LINKY_COST_SQL), 3
    )

    token = env_var(cfg, "HA_TOKEN")
    states = curl_json(
        cfg,
        run,
        f"{cfg.hass_url}/api/states",
        "-H",
        f"Authorization: Bearer {token}",
        "-H",
        "Content-Type: application/json",
    )

    def entities(suffix):
        return [e for e in states if e.get("entity_id", "").endswith(suffix)]

    def numeric(state):
        # Voltalis drops to "unknown"/"unavailable" between polls and for a while
        # after an HA restart; that is absence, not zero consumption, but a tile
        # cannot show absence, and treating it as 0 only ever understates.
        try:
            return float(state)
        except (TypeError, ValueError):
            return 0.0

    heater_wh = sum(numeric(e.get("state")) for e in entities("_daily_consumption"))
    rooms_on = sum(1 for e in entities("_device_switch") if e.get("state") == "on")

    return {
        # "Yesterday" is the last day the meter REPORTED, roughly two days back —
        # there is no honest way to show today, and labelling the lag would cost
        # more room than the number is worth.
        "day": f"{watt_hours(day_wh)} ({pct_delta(day_wh, day_mean)})",
        "cost": f"€{cost:,.2f} ({pct_delta(cost_mean, prev_mean)})",
        "heating": f"{watt_hours(heater_wh)} ({rooms_on} on)",
    }


# Single source for "which fetcher owns which stats key", used by both the daily
# refresh and the startup backfill. Keeping it a dict rather than a call list means
# a newly added widget cannot be wired into one and forgotten in the other.
def fetch_switch(cfg, run, now=None):
    # Death Plan Switch keeps its state in JSON files (hosts/rpi5/security/death-plan-switch.nix);
    # this service runs as root, so it reads them past their 0700 directory.
    def load(name):
        with open(os.path.join(cfg.switch_dir, name + ".json")) as f:
            return json.load(f)

    st, config = load("state"), load("config")
    contacts = load("contacts").get("contacts", [])
    now = time.time() if now is None else now
    stage = (st.get("cycle") or {}).get("stage")

    if stage == "fired":
        status = "fired"
    elif stage == "verify":
        status = "asking next of kin"
    elif stage == "checkin":
        status = "overdue"
    elif (st.get("paused_until") or 0) > now:
        status = "paused"
    else:
        status = "armed" if st.get("armed") else "off"

    due = st.get("next_due_at") if st.get("armed") else None
    if due:
        tz = zoneinfo.ZoneInfo(config.get("timezone") or "UTC")
        next_due = datetime.datetime.fromtimestamp(due, tz).strftime("%a %d/%m %H:%M")
    else:
        next_due = "-"

    confirmed = sum(1 for c in contacts if c.get("status") == "confirmed")
    return {
        "status": status,
        "next_due": next_due,
        "contacts": f"{confirmed}/{len(contacts)}",
    }


def fetch_pocketid(cfg, run, now=None):
    # Read-only SQLite, like karakeep. `sign_ins_7d` counts passkey sign-ins to
    # Pocket ID itself (SIGN_IN), not every app hand-off (CLIENT_AUTHORIZATION):
    # it is the number that drops to 0 when a family member stops being able to
    # log in. created_at is unix seconds.
    now = int(time.time() if now is None else now)
    since = now - 7 * 86400
    return {
        "users": sqlite_count(cfg, run, cfg.pocketid_db, "SELECT COUNT(*) FROM users;"),
        "apps": sqlite_count(
            cfg, run, cfg.pocketid_db, "SELECT COUNT(*) FROM oidc_clients;"
        ),
        "sign_ins_7d": sqlite_count(
            cfg,
            run,
            cfg.pocketid_db,
            f"SELECT COUNT(*) FROM audit_logs WHERE event = 'SIGN_IN' AND created_at > {since};",
        ),
    }


# Every mautrix bridge here is bridgev2 (Go): one `portal` row per chat, one `message` row
# per bridged message with a NANOSECOND timestamp, one `user_login` row per linked account.
# mautrix-discord is still the legacy schema (no user_login table): its query fails and the
# bridge counts as not linked.
MATRIX_BRIDGE_SQL = """
SELECT (SELECT COUNT(*) FROM user_login),
       (SELECT COUNT(*) FROM portal WHERE mxid IS NOT NULL),
       (SELECT COUNT(*) FROM message
         WHERE timestamp > (EXTRACT(EPOCH FROM now() - interval '7 days') * 1e9)::bigint);
"""


def fetch_matrix(cfg, run):
    # The Cinny tile: what the bridges carry into Matrix. `linked` is bridges with
    # a logged-in account over bridges deployed — a bridge whose login expired
    # (WhatsApp's 14-day phone check, say) drops it, and nothing else shows that.
    linked = chats = messages = 0
    for db in cfg.bridge_dbs:
        try:
            logins, portals, recent = (
                int(x or 0)
                for x in pg_superuser(cfg, run, db, MATRIX_BRIDGE_SQL).split("|")
            )
        except (RuntimeError, ValueError):
            continue
        linked += logins > 0
        chats += portals
        messages += recent
    return {
        "linked": f"{linked}/{len(cfg.bridge_dbs)}",
        "chats": chats,
        "messages_7d": messages,
    }


def fetch_blocky(cfg, run):
    # Prometheus counters, so every figure is "since blocky last started", hence the LIVE
    # key. `failed` counts REFUSED/SERVFAIL answers from the upstreams, which blocky passes
    # through without counting them in blocky_error_total (2026-11-24 Quad9 outage).
    metrics = parse_prometheus(curl_text(cfg, run, cfg.blocky_metrics_url))
    queries = _prom_sum(metrics, "blocky_query_total")
    blocked = _prom_sum(metrics, "blocky_response_total", "response_type", ("BLOCKED",))
    failed = _prom_sum(
        metrics, "blocky_response_total", "response_code", ("SERVFAIL", "REFUSED")
    ) + _prom_sum(metrics, "blocky_error_total")
    return {
        "queries": compact(queries),
        "blocked": f"{blocked / queries:.0%}" if queries else "-",
        "failed": int(failed),
    }


def fetch_hermes(cfg, run):
    # Hermes's cron jobs, every profile. A job that errors or gets auto-paused is
    # otherwise silent: the scheduler just stops delivering. `failing` counts
    # enabled jobs whose last run errored.
    jobs = []
    for path in sorted(
        glob.glob(os.path.join(cfg.hermes_home, "cron", "jobs.json"))
        + glob.glob(os.path.join(cfg.hermes_home, "profiles", "*", "cron", "jobs.json"))
    ):
        with open(path) as f:
            jobs += json.load(f).get("jobs", [])
    active = [j for j in jobs if j.get("enabled") and j.get("state") != "paused"]
    return {
        "jobs": len(active),
        "paused": len(jobs) - len(active),
        "failing": sum(1 for j in active if j.get("last_status") == "error"),
    }


# ── the "Écoute" and "Jeux" lines at the bottom of the page ──────────────────


# Every Spotify play and game session of the window, one row per track or game
# and day. Music minutes are the track's length; a game's are the session's
# `timeSpent`. Sessions logged without hours (steam-to-ryot's UNTIMED_ON,
# `startedOn` set) keep their day but not their time, as in journal-daily.
def fetch_onecli(cfg, run):
    # The router sends only brokered hosts to the gateway, so `errors` is what an
    # expired key or a rate limit looks like from here. Same last hour for both.
    used, errors, services = pg_superuser(
        cfg,
        run,
        "onecli",
        "SELECT (SELECT count(*) FROM request_logs WHERE injection_count > 0 AND recent),"
        " (SELECT count(*) FROM request_logs WHERE status >= 400 AND recent),"
        " (SELECT count(*) FROM secrets WHERE deleted_at IS NULL);".replace(
            "recent", "created_at > now() at time zone 'utc' - interval '1 hour'"
        ),
    ).split("|")
    return {
        "brokered": f"{int(used)}/h",
        "errors": f"{int(errors)}/h",
        "credentials": int(services),
    }


# Every complete of the last 90 days, one row per play, mapped to its line:
# music, games, or shows (Plex: episodes under their show, movies, anime). An
# episode hangs off a season, the season off its show. Week rows sum per local
# day; `last` is each line's most recent play, kept for a quiet week.
WEEK_SQL = """
WITH base AS (
  SELECT CASE e.entity_schema_slug WHEN 'music' THEN 'music'
              WHEN 'video-game' THEN 'games' ELSE 'shows' END AS line,
         coalesce(sh.name, e.name) AS name,
         CASE WHEN sh.id IS NULL THEN '' ELSE e.name END AS sub,
         CASE WHEN e.entity_schema_slug = 'music' THEN coalesce(e.external_id, '')
              ELSE '' END AS ext,
         CASE WHEN sh.id IS NOT NULL
                THEN coalesce(sh.properties->'images'->0->>'url', '')
              ELSE coalesce(e.properties->'images'->1->>'url',
                            e.properties->'images'->0->>'url', '') END AS cover,
         coalesce(sh.properties->>'sourceUrl', e.properties->>'sourceUrl', '') AS url,
         ev.occurred_at, ev.id,
         CASE WHEN e.entity_schema_slug = 'music'
                THEN coalesce((e.properties->>'duration')::numeric, 0) / 60
              WHEN e.entity_schema_slug = 'video-game' AND ev.properties ? 'startedOn' THEN 0
              WHEN e.entity_schema_slug = 'video-game'
                THEN coalesce((ev.properties->>'timeSpent')::numeric, 0)
              ELSE coalesce((ev.properties->>'timeSpent')::numeric,
                            (e.properties->>'runtime')::numeric, 0) END AS minutes
    FROM event ev JOIN entity e ON e.id = ev.entity_id
    LEFT JOIN LATERAL (
      SELECT s.id, s.name, s.properties
        FROM relationship r1
        JOIN relationship r2 ON r2.target_entity_id = r1.source_entity_id
                            AND r2.relationship_schema_slug = 'show-to-show-season'
        JOIN entity s ON s.id = r2.source_entity_id
       WHERE r1.target_entity_id = e.id
         AND r1.relationship_schema_slug = 'show-season-to-show-episode'
       LIMIT 1
    ) sh ON e.entity_schema_slug = 'show-episode'
   WHERE ev.event_schema_slug = 'complete'
     AND e.entity_schema_slug IN ('music', 'video-game', 'show-episode', 'movie', 'anime')
     AND ev.occurred_at >= now() - interval '90 days'
)
SELECT json_build_object(
  'rows', (SELECT coalesce(json_agg(t), '[]') FROM (
    SELECT line, name, ext, max(cover) AS cover, max(url) AS url,
           to_char(occurred_at AT TIME ZONE '{tz}', 'YYYY-MM-DD') AS day,
           count(*) AS plays, round(sum(minutes))::int AS minutes
      FROM base WHERE occurred_at >= '{start}'
     GROUP BY line, name, ext, day) t),
  'last', (SELECT coalesce(json_agg(t), '[]') FROM (
    SELECT DISTINCT ON (line) line, name, sub, cover, url,
           extract(epoch FROM occurred_at)::bigint AS at, round(minutes)::int AS minutes
      FROM base WHERE line <> 'music'
     ORDER BY line, occurred_at DESC, id DESC) t)
);
"""

# Past this, a line says when its connector last ran: spotify-to-ryot runs every
# 2 h, steam-to-ryot every 5 min, plex-to-ryot hourly. A failed last run says so
# at once.
WEEK_STALE_S = {"music": 3 * 3600, "games": 3600, "shows": 3 * 3600}


def _thumb(url):
    """A 36 px tile's image: IGDB's 180 px crop or TMDB's 185 px poster, not
    the multi-MB original."""
    if "images.igdb.com" in url:
        return re.sub(r"/t_[a-z0-9_]+/", "/t_thumb_2x/", url)
    if "image.tmdb.org" in url:
        return re.sub(r"/t/p/[a-z0-9]+/", "/t/p/w185/", url)
    return url


def unit_last_run(cfg, run, unit):
    """(epoch the oneshot `unit` last finished, whether it succeeded), or (None, False).

    The connectors' state files are no clock: spotify-to-ryot rewrites its cursor
    only when there are new plays, so a quiet evening looks like a broken sync.
    """
    try:
        out = run(
            [
                cfg.systemctl,
                "show",
                "--timestamp=unix",
                "-p",
                "Result",
                "-p",
                "ExecMainExitTimestamp",
                unit,
            ]
        )
    except Exception:  # noqa: BLE001 — no systemd (tests, a dev box): unknown
        return None, False
    props = dict(l.split("=", 1) for l in out.splitlines() if "=" in l)
    at = props.get("ExecMainExitTimestamp", "").lstrip("@")
    return (int(at) if at.isdigit() else None), props.get("Result") == "success"


def fetch_week(cfg, run, now=None, days=7, top=5):
    """The last `days` days of listening and playing, today included.

    Per line: minutes per day (oldest first), the total, and the top artists or
    games with a cover. `synced` is when the line's connector last finished, so
    the page can say a line is behind; `stale` is that judgement.
    """
    now = now or datetime.datetime.now().astimezone()
    first = now.date() - datetime.timedelta(days=days - 1)
    span = [(first + datetime.timedelta(days=i)).isoformat() for i in range(days)]
    start = datetime.datetime.combine(first, datetime.time.min, tzinfo=now.tzinfo)
    tz = getattr(now.tzinfo, "key", None) or "Europe/Paris"
    got = json.loads(
        pg_superuser(
            cfg, run, "ryotv2", WEEK_SQL.format(tz=tz, start=start.isoformat())
        )
        or "{}"
    )
    rows = got.get("rows") or []
    last = {r["line"]: r for r in got.get("last") or []}
    try:
        with open(cfg.spotify_artists) as f:
            artists = json.load(f)
    except FileNotFoundError:
        artists = {}

    out = {"days": span}
    for line, unit in (
        ("music", "spotify-to-ryot.service"),
        ("games", "steam-to-ryot.service"),
        ("shows", "plex-to-ryot.service"),
    ):
        per_day = dict.fromkeys(span, 0)
        groups = {}
        for r in rows:
            if r["line"] != line or r["day"] not in per_day:
                continue
            per_day[r["day"]] += r["minutes"]
            # A track counts for its first artist; an episode for its show; a
            # game or a movie for itself.
            if line == "music":
                name = (artists.get(r["ext"]) or "").split(", ")[0] or "Artiste inconnu"
            else:
                name = r["name"]
            g = groups.setdefault(
                name, {"name": name, "plays": 0, "minutes": 0, "best": -1}
            )
            g["plays"] += r["plays"]
            g["minutes"] += r["minutes"]
            # The cover of the artist's most played track, or of the game.
            if r["cover"] and r["plays"] > g["best"]:
                g.update(best=r["plays"], cover=_thumb(r["cover"]), url=r["url"])
        rank = "plays" if line == "music" else "minutes"
        ranked = sorted(groups.values(), key=lambda g: (-g[rank], g["name"]))
        at, ok = unit_last_run(cfg, run, unit)
        out[line] = {
            "minutes": [per_day[d] for d in span],
            "total": sum(per_day.values()),
            "plays": sum(g["plays"] for g in groups.values()),
            "count": len(groups),
            "top": [
                {k: g.get(k, "") for k in ("name", "plays", "minutes", "cover", "url")}
                for g in ranked[:top]
            ],
            "synced": at,
            "stale": not ok or at is None or now.timestamp() - at > WEEK_STALE_S[line],
        }
        if line in last:
            lr = last[line]
            out[line]["last"] = {
                "name": lr["name"],
                "sub": lr["sub"],
                "at": lr["at"],
                "minutes": lr["minutes"],
                "cover": _thumb(lr["cover"]),
                "url": lr["url"],
            }
    return out


# Fetched on every request instead of daily: cheap local reads, or a counter that resets
# on restart (blocky). LIVE_TTL caps how often each is refetched, since agenda costs one
# CalDAV REPORT per event calendar.
LIVE_KEYS = {
    "memos",
    "blocky",
    "onecli",
    "yesterday",
    "agenda",
    "listening",
    "week",
}

# A live key is refetched on request at most this often (seconds), so several
# open tabs or a reload do not each send a CalDAV REPORT or a Postgres query.
# The page polls every 5 min and again when it comes back to the foreground.
LIVE_TTL = {
    "agenda": 300,
    "week": 120,
    "listening": 60,
    "yesterday": 300,
    "onecli": 60,
}
_live_at = {}
_live_locks = {key: threading.Lock() for key in LIVE_KEYS}

FETCHERS = {
    "sure": fetch_sure,
    "wealthfolio": fetch_wealthfolio,
    "immich": fetch_immich,
    "nextcloud": fetch_nextcloud,
    "calino": fetch_calino,
    "openknowledge": fetch_openknowledge,
    "beszel": fetch_beszel,
    "karakeep": fetch_karakeep,
    "homeassistant": fetch_homeassistant,
    "paperless": fetch_paperless,
    "showmycards": fetch_showmycards,
    "reactiveresume": fetch_reactive_resume,
    "grampsweb": fetch_gramps_web,
    "vaultwarden": fetch_vaultwarden,
    "wakapi": fetch_wakapi,
    "dawarich": fetch_dawarich,
    "airtrail": fetch_airtrail,
    "forgejo": fetch_forgejo,
    "ryot": fetch_ryot,
    "romm": fetch_romm,
    "memos": fetch_memos,
    "freereps": fetch_freereps,
    "aperture": fetch_aperture,
    "switch": fetch_switch,
    "pocketid": fetch_pocketid,
    "matrix": fetch_matrix,
    "blocky": fetch_blocky,
    "hermes": fetch_hermes,
    "onecli": fetch_onecli,
    "yesterday": fetch_yesterday,
    "agenda": fetch_agenda,
    "listening": fetch_listening,
    "week": fetch_week,
}

# Every published key must have a fetcher and vice versa, or its tile reads empty forever.
# Checked by test_homepage_stats.py.


def run_fetcher(cfg, run, stats, key, log=None):
    """Run one fetcher, recording either its result or its error.

    Logged as well as recorded: Stats.error() MERGES into the existing entry, so a
    broken fetcher keeps publishing its last good numbers and the tile shows nothing
    wrong. `journalctl -u homepage-stats | grep 'fetch failed'` finds a stale tile.
    """
    try:
        stats.set(key, FETCHERS[key](cfg, run))
        return True
    except Exception as e:  # noqa: BLE001 — one broken service must not stop the rest
        stats.error(key, str(e))
        if log:
            log(f"{key} fetch failed: {e}")
        return False


# ── cache ────────────────────────────────────────────────────────────────────


def load_cache(cfg, stats, log=None):
    log = log or (lambda m: print(m, file=sys.stderr))
    try:
        with open(cfg.state_file) as f:
            payload = json.load(f)
        if payload.get("_schema") != STATS_SCHEMA:
            # Leave every key empty so backfill_missing does a full fetch, dated now.
            log(
                f"cache schema {payload.get('_schema')} != {STATS_SCHEMA}, refetching all"
            )
            return 0
        stats.replace_all(payload)
        return payload.get("_fetched_at", 0)
    except FileNotFoundError:
        return 0
    except Exception as e:  # noqa: BLE001
        log(f"cache load failed: {e}")
        return 0


def save_cache(cfg, stats, ts, log=None):
    log = log or (lambda m: print(m, file=sys.stderr))
    try:
        os.makedirs(cfg.state_dir, exist_ok=True)
        payload = stats.snapshot()
        payload["_fetched_at"] = ts
        payload["_schema"] = STATS_SCHEMA
        tmp = cfg.state_file + ".tmp"
        with open(tmp, "w") as f:
            json.dump(payload, f)
        os.replace(tmp, cfg.state_file)
    except Exception as e:  # noqa: BLE001
        log(f"cache save failed: {e}")


def backfill_missing(cfg, run, stats, fetched_at, log=None):
    """Populate keys the cache has no entry for. -> the timestamp to schedule from.

    Without this a new widget reads empty until the next daily tick. Only missing keys
    are fetched, so a restart does not wake the socket-activated services.

    The original timestamp is kept when there was one, so a new widget does not push the
    daily refresh back. On a cold cache this IS the first full fetch and dates from now.
    """
    log = log or (lambda m: print(m, file=sys.stderr))
    missing = stats.missing()
    if not missing:
        return fetched_at
    log(f"backfilling: {', '.join(missing)}")
    for key in missing:
        run_fetcher(cfg, run, stats, key, log=log)
    ts = fetched_at or time.time()
    save_cache(cfg, stats, ts)
    return ts


def refresh(
    cfg, run, stats, initial_fetched_at, sleep=time.sleep, once=False, log=None
):
    # Runs in the refresh thread, not at startup, so the HTTP listener comes up
    # immediately serving cached data rather than blocking on a cold-cache fetch.
    log = log or (lambda m: print(m, file=sys.stderr))
    last_fetched = backfill_missing(cfg, run, stats, initial_fetched_at, log=log)
    while True:
        # A key still empty after the backfill gets one more go in a minute: a rebuild
        # restarts homepage-stats together with the service it reads from, and the fetch
        # can lose that race.
        if stats.missing():
            sleep(RETRY_INTERVAL)
            backfill_missing(cfg, run, stats, last_fetched, log=log)
        next_due = last_fetched + cfg.refresh_interval
        wait = max(0, next_due - time.time())
        if wait:
            sleep(wait)
        try:
            for key in FETCHERS:
                run_fetcher(cfg, run, stats, key, log=log)
            last_fetched = time.time()
            save_cache(cfg, stats, last_fetched)
        except Exception as e:  # noqa: BLE001
            log(f"refresh error: {e}")
            # Retry in 1 hour on failure rather than waiting another full day.
            last_fetched = time.time() - cfg.refresh_interval + 3600
        if once:
            return last_fetched


def make_handler(stats, cfg=None, run=None, log=None):
    log = log or (lambda m: print(m, file=sys.stderr))

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            # Route off the stats keys; anything else (including /) serves the whole payload.
            if cfg and (m := MAP_PATH.fullmatch(self.path)):
                try:
                    with open(
                        os.path.join(_map_dir(cfg.journal_state), f"{m[1]}-{m[2]}.jpg"),
                        "rb",
                    ) as f:
                        body = f.read()
                except OSError:
                    self.send_error(404)
                    return
                self.send_response(200)
                self.send_header("Content-Type", "image/jpeg")
                self.send_header("Cache-Control", "max-age=86400")
                self.end_headers()
                self.wfile.write(body)
                return
            key = self.path.strip("/")
            if key in LIVE_KEYS and cfg:
                with _live_locks[key]:
                    age = time.monotonic() - _live_at.get(key, -1e9)
                    if age >= LIVE_TTL.get(key, 0):
                        run_fetcher(cfg, run, stats, key, log=log)
                        _live_at[key] = time.monotonic()
            data = stats.get(key) if key in stats else stats.snapshot()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(data).encode())

        def log_message(self, *a):
            pass

    return Handler


def main(env=None, run=None, server_class=http.server.ThreadingHTTPServer):
    cfg = Config.from_env(env)
    run = run or shell_runner
    stats = Stats()
    # Load cache synchronously before serving so a restart never returns
    # an empty payload while waiting on the daily refresh.
    initial_fetched_at = load_cache(cfg, stats)
    threading.Thread(
        target=refresh, args=(cfg, run, stats, initial_fetched_at), daemon=True
    ).start()
    server_class(("127.0.0.1", cfg.port), make_handler(stats, cfg, run)).serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
