"""paperless-ameli: ameli-cli's monthly statements into Paperless."""

import datetime as dt
import json
import tomllib
from types import SimpleNamespace

from test_paperless import FakePaperless

from nicos_scripts.paperless import ameli_sync


def env(tmp_path, **kw):
    return {
        "PAPERLESS_AMELI_STATE_DIR": str(tmp_path),
        "AMELI_CLI": "fake-ameli-cli",
        "AMELI_DOCUMENT_TYPE": "Assurance maladie",
        **kw,
    }


def downloads(tmp_path, *months):
    folder = tmp_path / "statements" / "RELEVES_MENSUELS"
    folder.mkdir(parents=True, exist_ok=True)
    for m in months:
        (folder / f"Relevé Mensuel {m}.pdf").write_bytes(b"%PDF-" + m.encode())
    (folder / "notes.pdf").write_bytes(b"not a statement")


def runner(calls, rc=0):
    def run(cmd, env):
        calls.append((cmd, env))
        return SimpleNamespace(wait=lambda: rc)

    return run


def creds(_env):
    return "13digits", "s3cret"


def main(e, run, client):
    return ameli_sync.main(e, run, client, creds=creds, driver=lambda p, e: None)


def test_uploads_each_statement_once(tmp_path, capsys):
    downloads(tmp_path, "2026-10", "2026-11")
    client, calls = FakePaperless(), []
    e = env(tmp_path)
    assert main(e, runner(calls), client) == 0
    names = [u[0] for u in client.uploads]
    assert names == [
        "2026-10-01 Ameli - Relevé mensuel 2026-10.pdf",
        "2026-11-01 Ameli - Relevé mensuel 2026-11.pdf",
    ]
    fields = dict(client.uploads[0][2])
    assert fields["created"] == "2026-10-01"
    assert fields["document_type"] is not None
    cmd, child = calls[0]
    assert cmd[:2] == ["fake-ameli-cli", "--config"] and cmd[-1] == "sync"
    assert (child["AMELI_LOGIN"], child["AMELI_PASSWORD"]) == ("13digits", "s3cret")
    # Second run: nothing new.
    assert main(e, runner(calls), client) == 0
    assert len(client.uploads) == 2
    assert "ameli:releves-mensuels:2026-10" in json.loads(
        (tmp_path / "sent.json").read_text()
    )


def test_since_skips_older_statements(tmp_path):
    downloads(tmp_path, "2026-09", "2026-11")
    client = FakePaperless()
    main(env(tmp_path, AMELI_SINCE="2026-11-01"), runner([]), client)
    assert [u[0][:7] for u in client.uploads] == ["2026-11"]


def test_failed_login_fails_the_run(tmp_path, capsys):
    client = FakePaperless()
    assert main(env(tmp_path), runner([], rc=1), client) == 1
    assert client.uploads == []
    assert "ameli: failed: RuntimeError" in capsys.readouterr().out


def test_config_reads_secrets_from_the_child_env(tmp_path):
    main(env(tmp_path), runner([]), FakePaperless())
    text = (tmp_path / "config.toml").read_text()
    cfg = tomllib.loads(text)
    assert cfg["auth"]["login"] == "command:printenv AMELI_LOGIN"
    assert cfg["auth"]["password"] == "command:printenv AMELI_PASSWORD"
    assert "s3cret" not in text
    assert cfg["paths"]["chrome_dir"] == str(tmp_path / "chrome")


def test_statement_dates():
    s = ameli_sync.Statement(path=None, date=dt.date(2026, 3, 1))
    assert (s.id, s.label) == ("2026-03", "Relevé mensuel 2026-03")


class FakeTab:
    def __init__(self, steps):
        self.steps, self.sent = list(steps), []

    def js(self, expr):
        if expr == ameli_sync.STEP:
            return self.steps.pop(0)
        self.sent.append(expr)


def test_drive_code_asks_reads_and_sends_the_code_once():
    tab = FakeTab(["", "ask", "ask", "code"])
    proc = SimpleNamespace(poll=lambda: None)
    reads = []

    def read(portal, since, env):
        reads.append(portal)
        return "123456"

    ameli_sync.drive_code(proc, {}, tab, read, sleep=lambda s: None)
    assert tab.sent[0] == ameli_sync.ASK and len(tab.sent) == 2
    assert '"123456"' in tab.sent[1] and "enrolerDevice" in tab.sent[1]
    assert reads == ["ameli"]


def test_drive_code_stops_when_ameli_cli_is_done():
    tab = FakeTab([])
    ameli_sync.drive_code(SimpleNamespace(poll=lambda: 0), {}, tab, None)
    assert tab.sent == []
