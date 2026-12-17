"""paperless-generali: Generali Patrimoine life-insurance letters into Paperless.

The client space (www.acces-clients.com, Generali's "e-cie vie" platform)
guards its login with a FriendlyCaptcha, a proof of work the page solves by
itself, then a one-time code. The run starts Chromium on a virtual display
(GENERALI_BROWSER, under xvfb-run) and drives it over the DevTools protocol.
The code goes out by SMS at login; e-mail is only offered as a resend after
3 minutes, so the run asks for it there and reads it from Proton (mail_otp).
Each contract's "Avenants et courriers" page lists the letters: amendments
(CoeVisAve), yearly statements and the IFI certificate (TraSuiTra?task=VoirPdf,
whose index is only valid in this session). Today's on-demand statement is
skipped. A document is keyed on its kind and date.

Env: GENERALI_VAULT_ITEM, GENERALI_BROWSER, GENERALI_DOCUMENT_TYPE,
GENERALI_CONTRACT_TYPE, GENERALI_TAX_TYPE, PAPERLESS_GENERALI_STATE_DIR,
PAPERLESS_GENERALI_DRY=1, PROTON_PASS_FILE, plus woob_bills' Paperless and
vault variables.
"""

import datetime as dt
import json
import os
import re
import sys
import time
import urllib.parse
from dataclasses import dataclass
from pathlib import Path
from types import SimpleNamespace

from . import mail_otp
from . import woob_bills as wb
from .navigo_bills import Browser, NavigoError, pdf_of

SITE = "https://www.acces-clients.com"
LETTERS = f"{SITE}/b2b2c/epargne/CoeConAve"
RESEND_AFTER = 185  # the site refuses a new code for 3 minutes
DATE = re.compile(r"(\d{2})/(\d{2})/(\d{4})")
MONTHS = (
    "janvier février mars avril mai juin juillet août septembre octobre"
    " novembre décembre"
).split()
MONTH = re.compile(r"(" + "|".join(MONTHS) + r")\s+(\d{4})", re.I)
LINK = re.compile(r"'(/b2b2c/(?:epargne/CoeVisAve|transaction/TraSuiTra)[^']*)'")

CLICK = """(re => { const a = [...document.querySelectorAll('a')].find(a =>
  new RegExp(re, 'i').test((a.innerText || '').trim()) && a.getClientRects().length > 0);
  if (a) a.click(); return !!a; })"""
SOLVED = (
    "(document.querySelector('input[name=\"frc-captcha-solution\"]')"
    " || {value: ''}).value.length > 20"
)
# Which page the browser is on: "code", "in" (contract list), "refused" or null
# (also while a page loads and has no body yet).
STATE = (
    "document.querySelector('input[name=codeVerificationOTP]') ? 'code'"
    " : location.pathname.endsWith('/EntAccCli') ? 'in'"
    " : /non correct|bloqu/i.test((document.body || {}).innerText || '') ? 'refused'"
    " : null"
)
CONTRACTS = r"""[...document.querySelectorAll('a[href*="task=DetailContrat"]')]
  .map(a => a.href).filter((h, i, all) => !/transac=/.test(h) && all.indexOf(h) === i)"""
# Each letter link (its click handler) with the text of its own row (the
# page is laid out in nested tables).
ROWS = r"""[...document.querySelectorAll('a[onclick]')].map(a => [
  ((a.closest('tr') || {}).innerText || '').replace(/\s+/g, ' ').trim(),
  a.getAttribute('onclick')])"""
# An amendment opens an HTML page ("Transmission du document en cours") that
# sends the browser on to the PDF (CoeVisAve?task=Image&token=…): that URL, or
# the one it frames or links to.
EMBEDDED = """(u => fetch(u, {credentials: 'include'}).then(r => r.text()).then(t => {
  const go = t.match(/location(?:\\.href)?\\s*=\\s*['"]([^'"]+)['"]/);
  if (go) return go[1];
  const d = new DOMParser().parseFromString(t, 'text/html');
  const e = d.querySelector('iframe[src],frame[src],embed[src],object[data]');
  const a = [...d.querySelectorAll('a[href]')].find(a =>
    /pdf|VoirPdf|telecharg/i.test(a.getAttribute('href')));
  return e ? e.getAttribute('src') || e.getAttribute('data')
    : a ? a.getAttribute('href') : null; }))"""


class GeneraliError(Exception):
    pass


def where(tab):
    """Field names and the page path only: no values."""
    return tab.js(
        "location.pathname + location.search.replace(/[0-9]{5,}/g, 'N') + ' | ' +"
        " [...document.querySelectorAll('input:not([type=hidden]),button')]"
        ".map(e => e.name || e.id || e.type).join(',')"
    )[:300]


def page_state(tab, timeout=60, sleep=time.sleep):
    """STATE once the page settles; a script broken by a navigation retries."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            return tab.wait(STATE, max(1, deadline - time.monotonic()))
        except NavigoError:
            sleep(2)
    return None


def type_into(tab, selector, text):
    tab.js(f"document.querySelector({json.dumps(selector)}).focus()")
    tab.call("Input.insertText", text=text)


def login(tab, credentials, read_code, now=time.time, sleep=time.sleep):
    """Log in up to the contract list. The login page needs the session the
    home page opens, so the run gets there through its "Accès client" link."""
    tab.go(f"{SITE}/", settle=6)
    tab.js(f"({CLICK})('^Accès client$')")
    sleep(8)
    if not tab.js("!!document.querySelector('input[name=loginSaisi]')"):
        raise GeneraliError(f"no login form (at {where(tab)})")
    tab.js("document.querySelector('#popin_tc_privacy_button_2')?.click()")
    user, password = credentials()
    type_into(tab, "input[name=loginSaisi]", user)
    type_into(tab, "#password_login", password)
    tab.js(
        "[...document.querySelectorAll('button')]"
        ".find(b => /vérifier/i.test(b.innerText))?.click()"
    )
    if not tab.wait(SOLVED, 120, settle=0):
        raise GeneraliError("the anti-robot check never finished")
    tab.js(f"({CLICK})('^Valider$')")
    state = page_state(tab, sleep=sleep)
    if state == "code":
        tab.js("document.querySelector('#sendCodeOtpBySms_false').click()")
        sleep(RESEND_AFTER)
        sent = int(now()) - 5
        tab.js("validerformulaire('/b2b2c/entreesite/EntAccLog?task=RenvoyerCodeOTP')")
        sleep(5)
        code = read_code(sent)
        if not code:
            raise GeneraliError("no code mail from Generali")
        type_into(tab, "input[name=codeVerificationOTP]", code)
        tab.js("validerformulaire('/b2b2c/entreesite/EntAccLog?task=ValiderCodeOTP')")
        state = page_state(tab, sleep=sleep)
    if state != "in":
        raise GeneraliError(f"login {state or 'stuck'} (at {where(tab)})")


def parse_row(text, handler):
    """(kind, date, path) of a letter row, or None (today's statement, a
    row without a date)."""
    link = LINK.search(handler or "")
    if not link:
        return None
    path = link.group(1)
    if "CoeVisAve" in path:
        kind = "avenant"
    elif re.search(r"fortune immobili|IFI", text):
        kind = "ifi"
    else:
        kind = "releve"
    day = DATE.search(text)
    if day:
        d, m, y = day.groups()
        date = dt.date(int(y), int(m), int(d))
    else:
        month = MONTH.search(text)
        if not month:
            return None
        y, m = int(month.group(2)), MONTHS.index(month.group(1).lower()) + 1
        date = dt.date(y + m // 12, m % 12 + 1, 1) - dt.timedelta(days=1)
    return kind, date, path


LABELS = {
    "avenant": "Avenant",
    "releve": "Relevé de situation",
    "ifi": "Attestation IFI",
}


@dataclass
class Doc:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    url: str
    label: str
    type: str


class Generali:
    """The woob-module surface woob_bills.collect() uses: one subscription
    per contract."""

    def __init__(self, tab):
        self.tab = tab

    def iter_subscription(self):
        contracts = self.tab.js(CONTRACTS) or []
        for i, url in enumerate(contracts):
            yield SimpleNamespace(id=f"contract{i}", url=url)

    def iter_documents(self, sub):
        # The letters page shows the contract last opened.
        self.tab.go(sub.url, settle=5)
        self.tab.go(LETTERS, settle=6)
        docs = {}
        for text, handler in self.tab.js(ROWS) or []:
            row = parse_row(text, handler)
            if row is None:
                continue
            kind, date, path = row
            label = re.sub(r"^[\d/ ]+", "", text).strip() or LABELS[kind]
            if kind == "releve":
                label = f"{LABELS[kind]} {date:%m-%Y}"
            key = f"{kind}-{date}"
            docs.setdefault(key, Doc(key, date, SITE + path, label, kind))
        return list(docs.values())

    def download_document(self, doc):
        data = pdf_of(self.tab, doc.url)
        if data is None and doc.type == "avenant":
            inner = self.tab.js(f"{EMBEDDED}({json.dumps(doc.url)})")
            if inner and not inner.startswith("javascript:"):
                data = pdf_of(self.tab, urllib.parse.urljoin(doc.url, inner))
        return data


def vault_login(env):
    from ..vaultwarden.agents import open_agent

    return open_agent(env).credentials(env["GENERALI_VAULT_ITEM"])[:2]


def main(env=os.environ, client=None):
    state = Path(env.get("PAPERLESS_GENERALI_STATE_DIR", "/var/lib/paperless-generali"))
    backend = wb.Backend(
        "generali",
        "generali",
        {},
        "Generali",
        env.get("GENERALI_DOCUMENT_TYPE", "Assurance vie"),
        types={
            "avenant": env.get("GENERALI_CONTRACT_TYPE", "Contrat"),
            "ifi": env.get("GENERALI_TAX_TYPE", "Déclaration fiscale"),
        },
    )
    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )
    browser = Browser(env["GENERALI_BROWSER"], state / "profile")
    try:

        def build(_backend):
            tab = browser.tab()
            login(
                tab,
                lambda: vault_login(env),
                lambda since: mail_otp.read_code("generali", since, env),
            )
            return Generali(tab)

        return wb.run(
            [backend],
            client,
            build,
            str(state / "sent.json"),
            dry=env.get("PAPERLESS_GENERALI_DRY") == "1",
        )
    finally:
        browser.close()


if __name__ == "__main__":
    sys.exit(main())
