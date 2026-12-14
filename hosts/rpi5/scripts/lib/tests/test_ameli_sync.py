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
    def run(cmd):
        calls.append(cmd)
        return SimpleNamespace(returncode=rc)

    return run


def test_uploads_each_statement_once(tmp_path, capsys):
    downloads(tmp_path, "2026-10", "2026-11")
    client, calls = FakePaperless(), []
    e = env(tmp_path)
    assert ameli_sync.main([], e, runner(calls), client) == 0
    names = [u[0] for u in client.uploads]
    assert names == [
        "2026-10-01 Ameli - Relevé mensuel 2026-10.pdf",
        "2026-11-01 Ameli - Relevé mensuel 2026-11.pdf",
    ]
    fields = dict(client.uploads[0][2])
    assert fields["created"] == "2026-10-01"
    assert fields["document_type"] is not None
    assert calls[0][:2] == ["fake-ameli-cli", "--config"] and calls[0][-1] == "sync"
    # Second run: nothing new.
    assert ameli_sync.main([], e, runner(calls), client) == 0
    assert len(client.uploads) == 2
    assert "ameli:releves-mensuels:2026-10" in json.loads(
        (tmp_path / "sent.json").read_text()
    )


def test_since_skips_older_statements(tmp_path):
    downloads(tmp_path, "2026-09", "2026-11")
    client = FakePaperless()
    ameli_sync.main([], env(tmp_path, AMELI_SINCE="2026-11-01"), runner([]), client)
    assert [u[0][:7] for u in client.uploads] == ["2026-11"]


def test_failed_login_fails_the_run(tmp_path, capsys):
    client = FakePaperless()
    assert ameli_sync.main([], env(tmp_path), runner([], rc=1), client) == 1
    assert client.uploads == []
    assert "ameli: failed: RuntimeError" in capsys.readouterr().out


def test_config_reads_secrets_through_a_command(tmp_path):
    ameli_sync.main([], env(tmp_path), runner([]), FakePaperless())
    cfg = tomllib.loads((tmp_path / "config.toml").read_text())
    assert cfg["auth"]["login"].startswith("command:") and cfg["auth"][
        "login"
    ].endswith(" login")
    assert cfg["auth"]["password"].endswith("--cred password")
    assert cfg["paths"]["chrome_dir"] == str(tmp_path / "chrome")


def test_cred_prints_the_vault_field(monkeypatch, capsys):
    monkeypatch.setattr(ameli_sync, "credentials", lambda e, f: f"<{f}>")
    assert ameli_sync.main(["--cred", "password"], {}) == 0
    assert capsys.readouterr().out == "<password>"


def test_statement_dates():
    s = ameli_sync.Statement(path=None, date=dt.date(2026, 3, 1))
    assert (s.id, s.label) == ("2026-03", "Relevé mensuel 2026-03")
