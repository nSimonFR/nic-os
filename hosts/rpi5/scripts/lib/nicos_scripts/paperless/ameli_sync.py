"""paperless-ameli: Ameli monthly statements into Paperless through ameli-cli.

Ameli's login sits behind a WAF that rejects plain HTTP clients and headless
browsers, so woob cannot log in. ameli-cli drives a real Chromium (here on a
virtual X display) and keeps its profile in the state dir: once a login has
passed the emailed code with "remember this device" ticked, later runs log in
alone for about six months. ameli-cli leaves the code step to a person, so
drive_code() does it over the same Chromium's DevTools port: it asks for the
code, reads it from Proton (mail_otp) and sends it with the box ticked.

ameli-cli writes `Relevé Mensuel YYYY-MM.pdf` files; this module presents them
to woob_bills.run() as one more backend, so uploads, dedup (sent.json) and the
exit code work as for woob.

The vault login is read once per run, here, and handed to ameli-cli in its
environment (AMELI_LOGIN / AMELI_PASSWORD), which its `command:` secrets read
back with printenv: the password never lands on disk. Not a vault lookup per
secret: ameli-cli kills a `command:` after 20 s and unlocking the vault (KDF in
Python) is slower than that on the Pi.

Env: AMELI_VAULT_ITEM, AMELI_CORRESPONDENT, AMELI_DOCUMENT_TYPE, AMELI_SINCE
(YYYY-MM-DD, older statements are skipped), AMELI_CLI (command, default
`ameli-cli`), PAPERLESS_AMELI_STATE_DIR, plus woob_bills' Paperless and vault
variables, mail_otp's Proton variables.
"""

import datetime as dt
import json
import os
import re
import shlex
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

from . import mail_otp
from . import woob_bills as wb

STATEMENT = re.compile(r"Relevé Mensuel (\d{4})-(\d{2})\.pdf$")
CDP_PORT = 9222  # ameli-cli's default DevTools port

# Which login step the page shows: "ask" (send me a code), "code" (type it).
STEP = """(() => {
  const vis = id => { const e = document.getElementById(id);
    return !!e && e.getClientRects().length > 0; };
  return vis('numOTP1') ? 'code' : vis('BoutonGenerationOTP') ? 'ask' : '';
})()"""
ASK = "document.getElementById('BoutonGenerationOTP').click(), 1"
SEND = """(code => {
  const set = (el, v) => {
    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, v);
    el.dispatchEvent(new Event('input', {bubbles: true}));
  };
  for (let i = 0; i < 6; i++) set(document.getElementById('numOTP' + (i + 1)), code[i]);
  const trust = document.getElementById('enrolerDevice');
  if (!trust.checked) trust.click();
  document.getElementById('id_r_cnx_btn_submit').click();
  return 1;
})(%s)"""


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


def drive_code(proc, env, tab=None, read=mail_otp.read_code, sleep=time.sleep):
    """While ameli-cli runs, pass Ameli's emailed-code step for it, once."""
    from .navigo_bills import Tab

    asked = None
    while proc.poll() is None:
        sleep(3)
        try:
            tab = tab or Tab(CDP_PORT, tries=1, match="ameli.fr")
            step = tab.js(STEP)
        except Exception:  # noqa: BLE001 - Chromium not up yet, or navigating
            tab = None
            continue
        if step == "ask" and asked is None:
            asked = int(time.time()) - 60
            tab.js(ASK)
        elif step == "code":
            code = read("ameli", asked or int(time.time()) - 600, env)
            if code:
                tab.js(SEND % json.dumps(code))
            return  # a wrong or missing code: ameli-cli times out, the run fails


def config_toml(state_dir):
    q = json.dumps  # TOML basic strings accept JSON string escapes
    return (
        "[auth]\n"
        'method = "password"\n'
        'login = "command:printenv AMELI_LOGIN"\n'
        'password = "command:printenv AMELI_PASSWORD"\n'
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


def credentials(env, opener=None):
    """(login, password) from the vault item AMELI_VAULT_ITEM."""
    from ..vaultwarden.agents import open_agent

    user, password = open_agent(env, opener).credentials(env["AMELI_VAULT_ITEM"])
    if not (user and password):
        raise ValueError("Ameli vault item has no username or password")
    return user, password


def main(
    env=None, runner=subprocess.Popen, client=None, creds=credentials, driver=drive_code
):
    env = os.environ if env is None else env
    state_dir = Path(env.get("PAPERLESS_AMELI_STATE_DIR", "/var/lib/paperless-ameli"))
    config = state_dir / "config.toml"
    config.write_text(config_toml(state_dir))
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
        login, password = creds(env)
        child = {**env, "AMELI_LOGIN": login, "AMELI_PASSWORD": password}
        proc = runner(cmd, env=child)
        driver(proc, env)
        rc = proc.wait()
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
