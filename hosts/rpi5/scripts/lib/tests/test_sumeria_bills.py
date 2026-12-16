"""paperless-sumeria: monthly statements from api.sumeria.eu with a captured token."""

import datetime as dt
import io
import json
import urllib.error
import urllib.parse

from test_paperless import FakePaperless

from nicos_scripts.paperless import sumeria_bills as sb

TODAY = dt.date(2026, 12, 16)
ACCOUNTS = {
    "items": [
        {
            "type": "wallet",
            "emitter_id": 11,
            "display_name": "Main",
            "creation_date": "2026-09-14 10:00",
        },
        {
            "type": "collect",
            "emitter_id": 22,
            "display_name": "Savings",
            "creation_date": "2026-10-01",
        },
    ]
}


def api(calls, expired=False):
    def get(url, token):
        calls.append(url)
        if expired:
            raise urllib.error.HTTPError(url, 401, "", {}, io.BytesIO())
        if url.endswith("/accounts"):
            return json.dumps(ACCOUNTS).encode()
        return b"%PDF-" + url.encode()

    return get


def run(tmp_path, calls, client, expired=False):
    (tmp_path / "t.json").write_text(json.dumps({"access_token": "tok"}))
    env = {
        "SUMERIA_TOKEN_FILE": str(tmp_path / "t.json"),
        "PAPERLESS_SUMERIA_STATE": str(tmp_path / "sent.json"),
    }
    logs = []
    rc = sb.main(env, client, TODAY, api(calls, expired), logs.append)
    return rc, logs


def test_every_account_month_is_filed_once(tmp_path):
    calls, client = [], FakePaperless()
    assert run(tmp_path, calls, client)[0] == 0
    assert sorted(n for n, _, _ in client.uploads) == [
        "2026-09-30 Sumeria - Relevé 09-2026 Main.pdf",
        "2026-10-31 Sumeria - Relevé 10-2026 Main.pdf",
        "2026-10-31 Sumeria - Relevé 10-2026 Savings.pdf",
        "2026-11-30 Sumeria - Relevé 11-2026 Main.pdf",
        "2026-11-30 Sumeria - Relevé 11-2026 Savings.pdf",
    ]
    q = urllib.parse.parse_qs(
        next(u for u in calls if "account_id=22" in u and "-11-" in u).split("?")[1]
    )
    assert q["account_type"] == ["collect"]
    assert (q["start_date"], q["end_date"]) == (
        ["2026-11-01T00:00:00+01:00"],
        ["2026-11-30T23:59:59+01:00"],
    )
    calls2 = []
    run(tmp_path, calls2, client)
    assert len(client.uploads) == 5 and all(u.endswith("/accounts") for u in calls2)


def test_an_expired_or_missing_token_waits_for_the_next_capture(tmp_path):
    client = FakePaperless()
    rc, logs = run(tmp_path, [], client, expired=True)
    assert rc == 0 and not client.uploads and "expired" in logs[0]
    logs = []
    assert sb.main({"SUMERIA_TOKEN_FILE": str(tmp_path / "none")}, log=logs.append) == 0
    assert "no captured token" in logs[0]
