"""paperless-sogessur: Sogessur insurance letters (SG's home, legal-protection
and everyday insurance) into Paperless.

SG files them in its e-documents space under one subscription, "Assurances
des biens et du quotidien" (get-all-engagements-courriers), which woob's
societegenerale module does not list. The run logs in with that woob module,
under the same backend name and storage as paperless-woob, so SG sees the
device it already trusts (no app validation). Then get-all-releves on the
insurance subscription returns the letters per contract and date
(assuDommageDocumentsResult), and edocument-authsec.pdf serves each one.

Env: SG_VAULT_ITEM, SOGESSUR_DOCUMENT_TYPE, SOGESSUR_LOOKBACK_YEARS,
PAPERLESS_WOOB_MODULES, PAPERLESS_WOOB_STATE_DIR (shared with paperless-woob),
PAPERLESS_SOGESSUR_DRY=1, plus woob_bills' Paperless and vault variables.
"""

import datetime as dt
import os
import re
import sys
from dataclasses import dataclass
from types import SimpleNamespace

from . import woob_bills as wb

ENGAGEMENTS = "/icd/epe/data/get-all-engagements-courriers-authsec.json"
RELEVES = "/icd/epe/data/get-all-releves-authsec.json"
PDF = "/icd/epe/pdf/edocument-authsec.pdf"
INSURANCE = "ASSURANCE_DOMMAGE"
CONTRACT = re.compile(r"^(?:Habitation|Protection juridique)", re.I)
JSON = {"Accept": "application/json"}


class SogessurError(Exception):
    pass


@dataclass
class Doc:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    label: str
    ref: str
    type: str = ""


def subscriptions(abonnements):
    """The ids of the insurance e-documents subscriptions."""
    return [
        a["prestationIdTechnique"]
        for a in abonnements.get("donnees", {}).get("listAbonnementEDocumentDto", [])
        if a.get("infosProduitPrestation", {}).get("produit") == INSURANCE
    ]


def letters(releves):
    """Doc per letter: keyed on its SG reference, labelled with the contract
    ("Habitation - …" → "Habitation") and the letter's own name."""
    result = (
        releves.get("donnees", {})
        .get("edocumentDto", {})
        .get("assuDommageDocumentsResult")
        or {}
    )
    docs = []
    for contract in result.get("listDocsAssuDommage", []):
        who = contract.get("prestationLabel", "")
        who = who.split(" - ")[0].split(" N°")[0].strip()
        for stamp, items in (contract.get("documents") or {}).items():
            day = dt.datetime.fromtimestamp(int(stamp) / 1000, dt.timezone.utc)
            # SG stamps local midnight: noon UTC lands on the right day.
            day = (day + dt.timedelta(hours=12)).date()
            for item in items:
                label = item.get("labelReleve") or "Document"
                if CONTRACT.match(who):
                    label = f"{who} - {label}"
                kind = (
                    "contract" if item.get("codeDocument", "").startswith("LB") else ""
                )
                docs.append(
                    Doc(
                        item["referenceTechniqueEncode"],
                        day,
                        label,
                        item["referenceTechniqueEncode"],
                        kind,
                    )
                )
    return docs


class Sogessur:
    """The woob-module surface woob_bills.collect() uses, over the logged-in
    woob SG browser's HTTP session."""

    def __init__(self, session, url, today=None, years=6):
        self.session, self.url = session, url
        today = today or dt.date.today()
        self.span = {
            "dt10_dateDebut": today.replace(year=today.year - years).strftime(
                "%d/%m/%Y"
            ),
            "dt10_dateFin": today.strftime("%d/%m/%Y"),
        }

    def get(self, path, **params):
        r = self.session.get(self.url(path), params=params, headers=JSON, timeout=60)
        r.raise_for_status()
        return r

    def iter_subscription(self):
        self.session.get(self.url("/icd/epe/index-authsec.html"), timeout=60)
        ids = subscriptions(self.get(ENGAGEMENTS).json())
        return [SimpleNamespace(id=f"assurances{i}", tech=t) for i, t in enumerate(ids)]

    def iter_documents(self, sub):
        reply = self.get(
            RELEVES, b64e200_prestationIdTechnique=sub.tech, **self.span
        ).json()
        if reply.get("commun", {}).get("statut") != "OK":
            raise SogessurError(f"documents list: {reply.get('commun')}")
        for doc in letters(reply):
            doc.tech = sub.tech
            yield doc

    def download_document(self, doc):
        r = self.get(
            PDF,
            b64e200_prestationIdTechnique=doc.tech,
            b64e200_refTechnique=doc.ref,
            b64e200_actionRequise="inline",
            an200_webView="false",
            **self.span,
        )
        return r.content if r.content[:4] == b"%PDF" else None


def main(env=os.environ, client=None):
    state = env.get("PAPERLESS_WOOB_STATE_DIR", "/var/lib/paperless-woob")
    backend = wb.Backend(
        "sogessur",
        "societegenerale",
        {},
        "Sogessur",
        env.get("SOGESSUR_DOCUMENT_TYPE", "Assurance habitation"),
        types={"contract": env.get("SOGESSUR_CONTRACT_TYPE", "Contrat")},
    )
    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )
    build_woob, close = wb.woob_builder(env["PAPERLESS_WOOB_MODULES"], state)
    try:

        def build(_backend):
            from ..vaultwarden.agents import open_agent

            user, password = open_agent(env).credentials(env["SG_VAULT_ITEM"])[:2]
            # paperless-woob's backend name: its storage holds the trusted device.
            sg = build_woob(
                wb.Backend(
                    "societegenerale",
                    "societegenerale",
                    {"login": user, "password": password},
                    "",
                    "",
                )
            )
            list(sg.iter_subscription())  # logs in
            browser = sg.browser
            return Sogessur(
                browser.session,
                browser.absurl,
                years=int(env.get("SOGESSUR_LOOKBACK_YEARS", "6")),
            )

        return wb.run(
            [backend],
            client,
            build,
            os.path.join(state, "sogessur-sent.json"),
            dry=env.get("PAPERLESS_SOGESSUR_DRY") == "1",
        )
    finally:
        close()


if __name__ == "__main__":
    sys.exit(main())
