"""paperless-kereis: Kereis (Cardif) loan-insurance letters and documents.

www.kereis.cardif.fr is a JSON API behind its single-page app: POST
/open/login-email (email, password) answers an xsrf token and sets the session
cookie; the account's authenticator code goes to /secure/challenge/authenticator
(TOTP key in the vault item). Each contract of /secure/contrats/details lists
its `courriers` (letters) and `documents`; /secure/v2/piece/<id> returns the
PDF. Pieces flagged `sensible` (health questionnaire, mandate…) need a code
sent by SMS on top: skipped. Plain HTTP; woob_bills.run() does the uploads,
dedup (sent.json) and the exit code.

Env: KEREIS_VAULT_ITEM, KEREIS_DOCUMENT_TYPE, PAPERLESS_KEREIS_STATE_DIR,
PAPERLESS_KEREIS_DRY=1, plus woob_bills' Paperless and vault variables.
"""

import base64
import datetime as dt
import hashlib
import hmac
import http.cookiejar
import json
import os
import struct
import sys
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from types import SimpleNamespace

from . import woob_bills as wb

API = "https://www.kereis.cardif.fr/api/public"
CLIENT_APP = "web CARDIF_FR 3.5.1"  # the web app's own x-client-app


def totp(secret, now=None):
    """RFC 6238 code (SHA-1, 6 digits, 30 s) for a base32 key."""
    key = base64.b32decode(secret + "=" * (-len(secret) % 8))
    counter = struct.pack(">Q", int(time.time() if now is None else now) // 30)
    digest = hmac.new(key, counter, hashlib.sha1).digest()
    offset = digest[-1] & 15
    code = struct.unpack(">I", digest[offset : offset + 4])[0] & 0x7FFFFFFF
    return f"{code % 1_000_000:06d}"


class Session:
    """Cookie jar + the xsrf header the API wants on every secure call."""

    def __init__(self, opener=None):
        jar = http.cookiejar.CookieJar()
        self.opener = opener or urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(jar)
        )
        self.xsrf = None

    def __call__(self, method, path, body=None):
        headers = {
            "Content-Type": "application/json",
            "x-client-app": CLIENT_APP,
            "x-client-ref": str(int(time.time() * 1000)),
        }
        if self.xsrf:
            headers["xsrf-token"] = self.xsrf
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(API + path, data, headers, method=method)
        with self.opener.open(req, timeout=60) as r:
            return r.read()


@dataclass
class Doc:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    label: str


class Kereis:
    """The woob-module surface woob_bills.collect() uses."""

    def __init__(self, email, password, secret, call=None):
        self.call = call or Session()
        reply = json.loads(
            self.call(
                "POST", "/open/login-email", {"email": email, "password": password}
            )
        )
        self.call.xsrf = reply["xsrf-token"]
        if reply.get("mfa", {}).get("actif") and not reply.get(
            "mfaValideAutomatiquement"
        ):
            self.call("POST", "/secure/challenge/authenticator", {"code": totp(secret)})

    def iter_subscription(self):
        contracts = json.loads(self.call("GET", "/secure/contrats/details"))
        return [SimpleNamespace(id=str(c["id"]), raw=c) for c in contracts]

    def iter_documents(self, contract):
        for kind in ("courriers", "documents"):
            for piece in contract.raw.get(kind, []):
                if piece.get("sensible"):
                    continue
                yield Doc(
                    str(piece["id"]),
                    dt.date.fromisoformat(piece["dateEmission"][:10]),
                    piece["libelle"].strip().capitalize(),
                )

    def download_document(self, doc):
        data = self.call("GET", f"/secure/v2/piece/{doc.id}")
        return data if data[:4] == b"%PDF" else None


def main(env=os.environ, client=None, site=None, log=print):
    state = Path(env.get("PAPERLESS_KEREIS_STATE_DIR", "/var/lib/paperless-kereis"))
    backend = wb.Backend(
        "kereis",
        "kereis",
        {},
        "Kereis Cardif",
        env.get("KEREIS_DOCUMENT_TYPE", "Assurance emprunteur"),
    )

    def build(_backend):
        if site is not None:
            return site
        from ..vaultwarden.agents import open_agent

        agent = open_agent(env)
        item = env["KEREIS_VAULT_ITEM"]
        email, password = agent.credentials(item)[:2]
        return Kereis(email, password, agent.totp_secret(item))

    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )
    return wb.run(
        [backend],
        client,
        build,
        str(state / "sent.json"),
        log=log,
        dry=env.get("PAPERLESS_KEREIS_DRY") == "1",
    )


if __name__ == "__main__":
    sys.exit(main())
