"""paperless-primeo: Primeo Énergie bills into Paperless.

The customer space (a Tripica backend) is a JSON API on its own origin: an
email and password give a JWT (POST /api/v1/login/jwt), and with it
/api/private/v1/file lists every document and /file/<ouid>/content returns the
PDF. No 2FA and no bot wall: plain HTTP. Bills, credit notes, payment
schedules, the contract and SEPA mandates are filed; woob_bills.run() does the
uploads, dedup (sent.json) and the exit code.

Env: PRIMEO_VAULT_ITEM, PRIMEO_DOCUMENT_TYPE (bills), PRIMEO_CONTRACT_TYPE,
PRIMEO_MANDATE_TYPE, PAPERLESS_PRIMEO_STATE_DIR, PAPERLESS_PRIMEO_DRY=1, plus
woob_bills' Paperless and vault variables.
"""

import datetime as dt
import json
import os
import sys
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from types import SimpleNamespace
from zoneinfo import ZoneInfo

from . import woob_bills as wb

SITE = "https://espace-client.primeo-energie.fr"
PARIS = ZoneInfo("Europe/Paris")
LABELS = {
    "BILL": "Facture",
    "CREDIT_NOTE": "Avoir",
    "ECHEANCIER": "Échéancier",
    "CONTRACT": "Contrat",
    "SEPA_MANDATE": "Mandat SEPA",
}


def http(path, token=None, body=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(SITE + path, data=data, headers=headers)
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read()


@dataclass
class Doc:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    label: str
    type: str


class Primeo:
    """The woob-module surface woob_bills.collect() uses."""

    def __init__(self, email, password, call=http):
        self.call = call
        reply = call("/api/v1/login/jwt", body={"email": email, "password": password})
        self.token = json.loads(reply)["token"]

    def iter_subscription(self):
        return [SimpleNamespace(id="primeo")]

    def iter_documents(self, _sub):
        files = json.loads(self.call("/api/private/v1/file", self.token))
        for f in files:
            kind = f.get("characteristics", {}).get("type", "")
            if kind not in LABELS:
                continue
            ms = f.get("functionalDate") or f["dateTimeCreate"]
            day = dt.datetime.fromtimestamp(ms / 1000, PARIS).date()
            stem = Path(f.get("fileName", "")).stem
            label = (
                f"{LABELS[kind]} {stem}"
                if kind in ("BILL", "CREDIT_NOTE")
                else LABELS[kind]
            )
            yield Doc(f["ouid"], day, label, kind)

    def download_document(self, doc):
        data = self.call(f"/api/private/v1/file/{doc.id}/content", self.token)
        return data if data[:4] == b"%PDF" else None


def main(env=os.environ, client=None, site=None, log=print):
    state = Path(env.get("PAPERLESS_PRIMEO_STATE_DIR", "/var/lib/paperless-primeo"))
    bills = env.get("PRIMEO_DOCUMENT_TYPE", "Facture")
    backend = wb.Backend(
        "primeo",
        "primeo",
        {},
        "Primeo Énergie",
        bills,
        types={
            "CONTRACT": env.get("PRIMEO_CONTRACT_TYPE", "Contrat"),
            "SEPA_MANDATE": env.get("PRIMEO_MANDATE_TYPE", "Document administratif"),
        },
    )

    def build(_backend):
        if site is not None:
            return site
        from ..vaultwarden.agents import open_agent

        email, password = open_agent(env).credentials(env["PRIMEO_VAULT_ITEM"])[:2]
        return Primeo(email, password)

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
        dry=env.get("PAPERLESS_PRIMEO_DRY") == "1",
    )


if __name__ == "__main__":
    sys.exit(main())
