"""paperless-sumeria: monthly statements from api.sumeria.eu with a captured token."""

import datetime as dt
import json
import urllib.parse

from test_paperless import FakePaperless

from nicos_scripts.paperless import sumeria_bills as sb

ACCOUNTS = {
    "items": [
        {
            "type": "wallet",
            "emitter_id": "11",
            "display_name": "Main",
            "creation_date": "2026-09-14 10:00:00",
        },
        {
            "type": "collect",
            "emitter_id": "22",
            "display_name": "Savings",
            "creation_date": "2026-10-01",
        },
    ]
}


class FakeApi:
    def __init__(self, expired=False):
        self.expired = expired
        self.calls = []

    def __call__(self, url, token):
        self.calls.append(url)
        assert token == "tok"
        if self.expired:
            raise sb.TokenExpired
        if url.endswith("/accounts"):
            return json.dumps(ACCOUNTS).encode()
        q = urllib.parse.parse_qs(urllib.parse.urlparse(url).query)
        return f"%PDF-{q['account_id'][0]}-{q['start_date'][0][:7]}".encode()


def env(tmp_path):
    (tmp_path / "tokens.json").write_text(json.dumps({"access_token": "tok"}))
    return {
        "SUMERIA_TOKEN_FILE": str(tmp_path / "tokens.json"),
        "SUMERIA_DOCUMENT_TYPE": "Relevé bancaire",
        "PAPERLESS_SUMERIA_STATE_DIR": str(tmp_path),
    }


def test_months_run_from_the_opening_to_the_last_complete_one():
    assert sb.months(dt.date(2026, 10, 20), dt.date(2026, 12, 16)) == [
        (2026, 11),
        (2026, 10),
    ]
    assert sb.months(dt.date(2026, 12, 1), dt.date(2026, 12, 16)) == []


def test_periods_are_the_months_bounds_in_paris_time():
    assert sb.period(2026, 11) == (
        "2026-11-01T00:00:00+01:00",
        "2026-11-30T23:59:59+01:00",
    )
    assert sb.period(2026, 8) == (
        "2026-08-01T00:00:00+02:00",
        "2026-08-31T23:59:59+02:00",
    )


def test_every_account_month_is_filed_once(tmp_path):
    api, client, logs = FakeApi(), FakePaperless(), []
    e = env(tmp_path)
    assert (
        sb.main(e, client=client, today=dt.date(2026, 12, 16), get=api, log=logs.append)
        == 0
    )
    names = sorted(n for n, _, _ in client.uploads)
    assert names == [
        "2026-09-30 Sumeria - Relevé 09-2026 Main.pdf",
        "2026-10-31 Sumeria - Relevé 10-2026 Main.pdf",
        "2026-10-31 Sumeria - Relevé 10-2026 Savings.pdf",
        "2026-11-30 Sumeria - Relevé 11-2026 Main.pdf",
        "2026-11-30 Sumeria - Relevé 11-2026 Savings.pdf",
    ]
    statement = next(u for u in api.calls if "account_id=22" in u and "2026-11" in u)
    assert "account_type=collect" in statement
    # A second run only checks the accounts.
    api2 = FakeApi()
    sb.main(e, client=client, today=dt.date(2026, 12, 16), get=api2, log=logs.append)
    assert len(client.uploads) == 5 and all(u.endswith("/accounts") for u in api2.calls)


def test_an_expired_token_waits_for_the_next_capture(tmp_path):
    logs = []
    client = FakePaperless()
    rc = sb.main(
        env(tmp_path),
        client=client,
        today=dt.date(2026, 12, 16),
        get=FakeApi(expired=True),
        log=logs.append,
    )
    assert rc == 0 and not client.uploads and "expired" in logs[0]


def test_no_token_file_yet_is_a_clean_noop(tmp_path):
    logs = []
    e = {"SUMERIA_TOKEN_FILE": str(tmp_path / "missing.json")}
    assert sb.main(e, client=FakePaperless(), get=FakeApi(), log=logs.append) == 0
    assert "no captured token" in logs[0]


def test_since_trims_old_months(tmp_path):
    client = FakePaperless()
    e = {**env(tmp_path), "SUMERIA_SINCE": "2026-11-01"}
    sb.main(
        e, client=client, today=dt.date(2026, 12, 16), get=FakeApi(), log=lambda m: None
    )
    assert sorted(n[:10] for n, _, _ in client.uploads) == ["2026-11-30", "2026-11-30"]
