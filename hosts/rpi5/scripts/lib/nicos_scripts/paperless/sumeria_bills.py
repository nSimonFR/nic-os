"""paperless-sumeria: Sumeria monthly account statements into Paperless.

api.sumeria.eu serves them to the app with its access token as a Bearer; that
token (dead within ~1 h) is the one tailnet-mitm captures when the app is opened over
the exit node, so a path unit runs this on each capture. It files every month
not yet sent, for every account since it was opened. An expired token is not
an error: the next capture runs it again.

Env: SUMERIA_TOKEN_FILE, SUMERIA_DOCUMENT_TYPE, PAPERLESS_SUMERIA_DRY=1, plus
woob_bills' Paperless variables.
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
from types import SimpleNamespace
from zoneinfo import ZoneInfo

from . import woob_bills as wb

API = "https://api.sumeria.eu"
PARIS = ZoneInfo("Europe/Paris")
STATE = "/var/lib/paperless-sumeria/sent.json"


def http_get(url, token):
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read()


def months(opened, today):
    """(year, month) from `opened`'s month to the last complete one."""
    y, m = today.year, today.month
    while True:
        y, m = (y, m - 1) if m > 1 else (y - 1, 12)
        if (y, m) < (opened.year, opened.month):
            return
        yield y, m


@dataclass
class Doc:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    label: str
    url: str


class Sumeria:
    """The woob-module surface woob_bills.collect() uses."""

    def __init__(self, token, today, get=http_get):
        self.token, self.today, self.get = token, today, get

    def iter_subscription(self):
        data = json.loads(self.get(f"{API}/accounts", self.token))
        return [
            SimpleNamespace(
                id=str(a["emitter_id"]),  # what the statements call account_id
                type=a["type"],
                name=a.get("display_name") or a["type"],
                opened=dt.date.fromisoformat(str(a.get("creation_date"))[:10]),
            )
            for a in data.get("items", [])
        ]

    def iter_documents(self, account):
        for y, m in months(account.opened, self.today):
            last = calendar.monthrange(y, m)[1]
            query = urllib.parse.urlencode(
                {
                    "account_id": account.id,
                    "account_type": account.type,
                    "start_date": dt.datetime(y, m, 1, tzinfo=PARIS).isoformat(),
                    "end_date": dt.datetime(
                        y, m, last, 23, 59, 59, tzinfo=PARIS
                    ).isoformat(),
                }
            )
            yield Doc(
                f"{y}-{m:02d}",
                dt.date(y, m, last),
                f"Relevé {m:02d}/{y} {account.name}",
                f"{API}/bankstatements?{query}",
            )

    def download_document(self, doc):
        data = self.get(doc.url, self.token)
        return data if data[:4] == b"%PDF" else None


def main(env=os.environ, client=None, today=None, get=http_get, log=print):
    try:
        with open(env["SUMERIA_TOKEN_FILE"]) as f:
            token = json.load(f)["access_token"]
    except (OSError, KeyError, ValueError):
        log("sumeria: no captured token yet")
        return 0
    site = Sumeria(token, today or dt.datetime.now(PARIS).date(), get)
    try:
        site.iter_subscription()  # the token check, before Paperless wakes
    except urllib.error.HTTPError as e:
        if e.code != 401:
            raise
        log("sumeria: token expired; the next app open runs this again")
        return 0
    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env["PAPERLESS_URL"], env["PAPERLESS_USER"], f.read().strip()
            )
    backend = wb.Backend(
        "sumeria", "sumeria", {}, "Sumeria", env.get("SUMERIA_DOCUMENT_TYPE", "")
    )
    return wb.run(
        [backend],
        client,
        lambda _b: site,
        env.get("PAPERLESS_SUMERIA_STATE", STATE),
        log=log,
        dry=env.get("PAPERLESS_SUMERIA_DRY") == "1",
    )


if __name__ == "__main__":
    sys.exit(main())
