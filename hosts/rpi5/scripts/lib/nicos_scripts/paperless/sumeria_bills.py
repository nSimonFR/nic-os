"""paperless-sumeria: Sumeria monthly account statements (PDF) into Paperless.

The app reads them from api.sumeria.eu with the session's access token as a
Bearer (`GET /bankstatements?account_id=<emitter_id>&account_type=<type>&
start_date=…&end_date=…`). There is no login to automate: the token is the one
tailnet-mitm captures when the app is opened over the exit node, and it lives
about 3 hours. So this runs when the token file changes (a path unit), files
every month not yet sent, of every account, since the account was opened (or
SUMERIA_SINCE), and stops at the last complete month. An expired token is not
an error: the next capture runs it again.

Uploads, dedup (sent.json), the no-ai tag and the exit code are woob_bills.run().

Env: SUMERIA_TOKEN_FILE, SUMERIA_CORRESPONDENT, SUMERIA_DOCUMENT_TYPE,
SUMERIA_SINCE (YYYY-MM-DD), PAPERLESS_SUMERIA_STATE_DIR, PAPERLESS_SUMERIA_DRY=1,
plus woob_bills' Paperless variables.
"""

import calendar
import datetime as dt
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from zoneinfo import ZoneInfo

from . import woob_bills as wb

API = "https://api.sumeria.eu"
PARIS = ZoneInfo("Europe/Paris")
UA = "Sumeria/1 CFNetwork Darwin"


class TokenExpired(Exception):
    pass


def http_get(url, token, timeout=60):
    req = urllib.request.Request(
        url, headers={"Authorization": f"Bearer {token}", "User-Agent": UA}
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.read()
    except urllib.error.HTTPError as e:
        if e.code == 401:
            raise TokenExpired from e
        raise


def months(first, today):
    """(year, month) from `first`'s month to the last complete one, newest first."""
    y, m = today.year, today.month
    out = []
    while True:
        m -= 1
        if m == 0:
            y, m = y - 1, 12
        if (y, m) < (first.year, first.month):
            return out
        out.append((y, m))


def period(year, month):
    """The app's start/end dates: the month's bounds in Paris time."""
    last = calendar.monthrange(year, month)[1]
    start = dt.datetime(year, month, 1, tzinfo=PARIS)
    end = dt.datetime(year, month, last, 23, 59, 59, tzinfo=PARIS)
    return start.isoformat(), end.isoformat()


@dataclass
class Account:
    id: str  # emitter_id: what the statements endpoint calls account_id
    type: str
    name: str
    opened: dt.date


@dataclass
class Doc:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    label: str
    url: str
    format: str = "pdf"
    has_file: bool = True


def accounts_of(data):
    out = []
    for a in data.get("items", []):
        created = str(a.get("creation_date") or a.get("created_at") or "")[:10]
        try:
            opened = dt.date.fromisoformat(created)
        except ValueError:
            opened = dt.date(2022, 1, 1)
        name = a.get("display_name") or a.get("name") or a.get("subtype") or a["type"]
        out.append(Account(str(a["emitter_id"]), a["type"], name, opened))
    return out


class Sumeria:
    """The woob-module surface woob_bills.collect() uses."""

    def __init__(self, token, today, since=None, get=http_get):
        self.token = token
        self.today = today
        self.since = since
        self.get = get

    def iter_subscription(self):
        return accounts_of(json.loads(self.get(f"{API}/accounts", self.token)))

    def iter_documents(self, account):
        first = max(account.opened, self.since) if self.since else account.opened
        for year, month in months(first, self.today):
            start, end = period(year, month)
            query = urllib.parse.urlencode(
                {
                    "account_id": account.id,
                    "account_type": account.type,
                    "start_date": start,
                    "end_date": end,
                }
            )
            yield Doc(
                id=f"{year}-{month:02d}",
                date=dt.date(year, month, calendar.monthrange(year, month)[1]),
                label=f"Relevé {month:02d}/{year} {account.name}",
                url=f"{API}/bankstatements?{query}",
            )

    def download_document(self, doc):
        data = self.get(doc.url, self.token)
        return data if data[:4] == b"%PDF" else None


def backend(env):
    since = env.get("SUMERIA_SINCE")
    return wb.Backend(
        name="sumeria",
        module="sumeria",
        params={},
        correspondent=env.get("SUMERIA_CORRESPONDENT", "Sumeria"),
        document_type=env.get("SUMERIA_DOCUMENT_TYPE", ""),
        since=dt.date.fromisoformat(since) if since else None,
    )


def main(env=None, client=None, today=None, get=http_get, log=print):
    env = os.environ if env is None else env
    state_dir = Path(
        env.get("PAPERLESS_SUMERIA_STATE_DIR", "/var/lib/paperless-sumeria")
    )
    today = today or dt.datetime.now(PARIS).date()
    try:
        token = json.loads(Path(env["SUMERIA_TOKEN_FILE"]).read_text())["access_token"]
    except (FileNotFoundError, KeyError, json.JSONDecodeError):
        log("sumeria: no captured token yet")
        return 0
    site = Sumeria(token, today, backend(env).since, get)
    try:
        # The accounts call doubles as the token check, before Paperless wakes.
        site.iter_subscription()
    except TokenExpired:
        log("sumeria: token expired; the next app open runs this again")
        return 0
    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )
    return wb.run(
        [backend(env)],
        client,
        lambda _b: site,
        str(state_dir / "sent.json"),
        log=log,
        dry=env.get("PAPERLESS_SUMERIA_DRY") == "1",
    )


if __name__ == "__main__":
    sys.exit(main())
