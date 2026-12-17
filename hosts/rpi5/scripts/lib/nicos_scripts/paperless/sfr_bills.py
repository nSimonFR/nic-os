"""paperless-sfr: RED by SFR box bills into Paperless.

SFR's login (Keycloak behind an F5 bot defence that guards the login POST)
needs a real Chromium: the run starts one on a virtual display (SFR_BROWSER,
under xvfb-run) with a profile in the state dir and drives it over the
DevTools protocol, typing the vault login as key input. "Rester connecté"
keeps the session in the profile, so most runs skip the form. The bills page
links each PDF as /facture-fixe/telecharger/facture/<account>-<n>.pdf, n
counting from the newest, so a bill is keyed on its date, not on n. A code or
any other page after the login fails the run (once a month, never in a loop:
SFR blocks accounts that retry).

Env: SFR_VAULT_ITEM, SFR_BROWSER, SFR_DOCUMENT_TYPE, PAPERLESS_SFR_STATE_DIR,
PAPERLESS_SFR_DRY=1, plus woob_bills' Paperless and vault variables.
"""

import datetime as dt
import json
import os
import re
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from types import SimpleNamespace

from . import woob_bills as wb
from .navigo_bills import Browser, pdf_of

SITE = "https://espace-client-red.sfr.fr"
BILLS = f"{SITE}/facture-fixe/consultation"
DATE = re.compile(r"(\d{2})/(\d{2})/(\d{4})")

# Each bill link with the dates of its row (the bill date is the last one).
ROWS = r"""[...document.querySelectorAll('a[href*="/telecharger/facture/"]')].map(a => {
  let e = a, m = null;
  for (let k = 0; k < 8 && e && !m; k++) {
    m = (e.innerText || '').match(/\d{2}\/\d{2}\/\d{4}/g); e = e.parentElement;
  }
  return [a.href, m || []];
})"""
MORE = """(() => { const b = [...document.querySelectorAll('button')].find(b =>
  /Voir plus de factures/.test(b.innerText) && b.getClientRects().length > 0);
  if (b) b.click(); return !!b; })()"""


class SfrError(Exception):
    pass


def login(tab, credentials):
    """Reach the bills page, typing the vault login when SFR asks for it."""
    tab.go(BILLS, settle=12)
    if tab.js("!!document.querySelector('input#username')"):
        tab.js(
            "(() => { const b = [...document.querySelectorAll('button')]"
            ".find(b => /Tout refuser/.test(b.innerText)); if (b) b.click(); })()"
        )
        user, password = credentials()
        for sel, text in (("input#username", user), ("input#password", password)):
            tab.js(f"document.querySelector({json.dumps(sel)}).focus()")
            tab.call("Input.insertText", text=text)
            time.sleep(0.5)
        tab.js("document.querySelector('button#identifier').click()")
        time.sleep(15)
    if not tab.js("location.href").startswith(BILLS):
        # Field names and the heading only: no values.
        where = tab.js(
            "location.host + location.pathname + ' | ' +"
            " [...document.querySelectorAll('input:not([type=hidden]),button')]"
            ".map(e => e.name || e.id || e.type).join(',') + ' | ' +"
            " ((document.querySelector('h1,h2') || {}).innerText || '').trim()"
        )
        raise SfrError(f"no bills page after login (at {where[:300]})")


@dataclass
class Doc:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    url: str
    label: str = "Facture"


class Sfr:
    """The woob-module surface woob_bills.collect() uses."""

    def __init__(self, tab):
        self.tab = tab

    def iter_subscription(self):
        return [SimpleNamespace(id="red-fixe")]

    def iter_documents(self, _sub):
        for _ in range(10):
            if not self.tab.js(MORE):
                break
            time.sleep(3)
        for url, dates in self.tab.js(ROWS) or []:
            if not dates:
                continue
            d, m, y = DATE.match(dates[-1]).groups()
            day = dt.date(int(y), int(m), int(d))
            yield Doc(day.isoformat(), day, url)

    def download_document(self, doc):
        return pdf_of(self.tab, doc.url)


def vault_login(env):
    from ..vaultwarden.agents import open_agent

    return open_agent(env).credentials(env["SFR_VAULT_ITEM"])[:2]


def main(env=os.environ, client=None):
    state = Path(env.get("PAPERLESS_SFR_STATE_DIR", "/var/lib/paperless-sfr"))
    backend = wb.Backend(
        "sfr", "sfr", {}, "SFR", env.get("SFR_DOCUMENT_TYPE", "Facture télécom")
    )
    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )
    browser = Browser(env["SFR_BROWSER"], state / "profile")
    try:

        def build(_backend):
            tab = browser.tab()
            login(tab, lambda: vault_login(env))
            return Sfr(tab)

        return wb.run(
            [backend],
            client,
            build,
            str(state / "sent.json"),
            dry=env.get("PAPERLESS_SFR_DRY") == "1",
        )
    finally:
        browser.close()


if __name__ == "__main__":
    sys.exit(main())
