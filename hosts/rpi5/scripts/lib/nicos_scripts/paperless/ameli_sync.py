"""paperless-ameli: Ameli monthly statements into Paperless through ameli-cli.

Ameli's login sits behind a WAF that rejects plain HTTP clients and headless
browsers, so woob cannot log in. ameli-cli drives a real Chromium (here on a
virtual X display) and keeps its profile in the state dir: once a login has
passed the emailed code with "trust this device" ticked, later runs log in
alone for about six months. When Ameli asks for a code again, ameli-cli waits
for it, times out and the run fails (alert): redo the first login by hand.

ameli-cli writes `Relevé Mensuel YYYY-MM.pdf` files; this module presents them
to woob_bills.run() as one more backend, so uploads, dedup (sent.json) and the
exit code work as for woob.

`python -m nicos_scripts.paperless.ameli_sync --cred login|password` prints
the vault login: ameli-cli resolves its `command:` secrets through it, so the
password never lands on disk.

Env: AMELI_VAULT_ITEM, AMELI_CORRESPONDENT, AMELI_DOCUMENT_TYPE, AMELI_SINCE
(YYYY-MM-DD, older statements are skipped), AMELI_CLI (command, default
`ameli-cli`), PAPERLESS_AMELI_STATE_DIR, plus woob_bills' Paperless and vault
variables.
"""

import datetime as dt
import json
import os
import re
import shlex
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

from . import woob_bills as wb

STATEMENT = re.compile(r"Relevé Mensuel (\d{4})-(\d{2})\.pdf$")


@dataclass
class Statement:
    path: Path
    date: dt.date
    format: str = "pdf"
    has_file: bool = True

    @property
    def id(self):
        return self.date.strftime("%Y-%m")

    @property
    def label(self):
        return f"Relevé mensuel {self.id}"


@dataclass
class Subscription:
    id: str = "releves-mensuels"


class Statements:
    """The woob-module surface woob_bills.collect() uses, over a folder."""

    def __init__(self, folder):
        self.folder = Path(folder)

    def iter_subscription(self):
        return [Subscription()]

    def iter_documents(self, _sub):
        for path in sorted(self.folder.rglob("*.pdf")):
            m = STATEMENT.search(path.name)
            if m:
                yield Statement(path, dt.date(int(m[1]), int(m[2]), 1))

    def download_document(self, doc):
        return doc.path.read_bytes()


def config_toml(state_dir, cred_cmd):
    q = json.dumps  # TOML basic strings accept JSON string escapes
    return (
        "[auth]\n"
        'method = "password"\n'
        f"login = {q('command:' + cred_cmd + ' login')}\n"
        f"password = {q('command:' + cred_cmd + ' password')}\n"
        "[paths]\n"
        f"download_dir = {q(str(Path(state_dir) / 'statements'))}\n"
        f"chrome_dir = {q(str(Path(state_dir) / 'chrome'))}\n"
        f"session_cache = {q(str(Path(state_dir) / 'session.json'))}\n"
    )


def backend(env):
    since = env.get("AMELI_SINCE")
    return wb.Backend(
        name="ameli",
        module="ameli-cli",
        params={},
        correspondent=env.get("AMELI_CORRESPONDENT", "Ameli"),
        document_type=env.get("AMELI_DOCUMENT_TYPE", ""),
        since=dt.date.fromisoformat(since) if since else None,
    )


def credentials(env, field, opener=None):
    from ..vaultwarden.agents import open_agent

    user, password = open_agent(env, opener).credentials(env["AMELI_VAULT_ITEM"])
    return user if field == "login" else password


def main(argv=None, env=None, runner=subprocess.run, client=None):
    argv = sys.argv[1:] if argv is None else argv
    env = os.environ if env is None else env
    if argv[:1] == ["--cred"]:
        print(credentials(env, argv[1]), end="")
        return 0
    state_dir = Path(env.get("PAPERLESS_AMELI_STATE_DIR", "/var/lib/paperless-ameli"))
    config = state_dir / "config.toml"
    cred_cmd = (
        f"{shlex.quote(sys.executable)} -m nicos_scripts.paperless.ameli_sync --cred"
    )
    config.write_text(config_toml(state_dir, cred_cmd))
    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )

    def build(_backend):
        cmd = [
            *shlex.split(env.get("AMELI_CLI", "ameli-cli")),
            "--config",
            str(config),
            "sync",
        ]
        rc = runner(cmd).returncode
        if rc != 0:
            raise RuntimeError(f"ameli-cli sync exited {rc} (a new login code needed?)")
        return Statements(state_dir / "statements")

    return wb.run(
        [backend(env)],
        client,
        build,
        str(state_dir / "sent.json"),
        dry=env.get("PAPERLESS_AMELI_DRY") == "1",
    )


if __name__ == "__main__":
    sys.exit(main())
