"""paperless-openai: ChatGPT subscription invoices into Paperless.

OpenAI mails no receipts for ChatGPT, so the run logs in: Chromium on a
virtual display (OPENAI_BROWSER, under xvfb-run; Cloudflare lets it through)
with a profile in the state dir, driven over the DevTools protocol. The login
is the vault item's e-mail, password and authenticator code (its TOTP key).
ChatGPT's /backend-api/payments/customer_portal then hands out a Stripe
billing portal session (pay.openai.com); its History page links each invoice
to its public Stripe page, invoice.stripe.com/i/<account>/<id>, whose PDF is
pay.stripe.com/invoice/<account>/<id>/pdf (plain HTTP). Only paid invoices
are filed, keyed on their number.

Env: OPENAI_VAULT_ITEM, OPENAI_BROWSER, OPENAI_DOCUMENT_TYPE,
PAPERLESS_OPENAI_STATE_DIR, PAPERLESS_OPENAI_DRY=1, plus woob_bills'
Paperless and vault variables.
"""

import datetime as dt
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from types import SimpleNamespace

from . import woob_bills as wb
from .kereis_bills import totp
from .navigo_bills import Browser, NavigoError

LOGIN = "https://chatgpt.com/auth/login"
SESSION = "fetch('/api/auth/session').then(r => r.json()).then(j => j.accessToken || null).catch(() => null)"
MONTHS = "jan feb mar apr may jun jul aug sep oct nov dec".split()
PAID = re.compile(r"Paid (\w{3})\w* (\d{1,2}), (\d{4})")
NUMBER = re.compile(r"\b([A-Z0-9]{6,}-\d{4})\b")
# Each invoice row of the History page: its Stripe link and its text.
ROWS = r"""[...document.querySelectorAll('li')]
  .filter(li => li.querySelector('a[href*="invoice.stripe.com/i/"]'))
  .map(li => [li.querySelector('a[href*="invoice.stripe.com/i/"]').href,
              (li.innerText || '').replace(/\s+/g, ' ').trim()])"""
READY = (
    "document.querySelector('input[name=username]') ? 'form'"
    " : /chatgpt\\.com\\/?$/.test(location.href.split('?')[0])"
    " && document.querySelector('nav') ? 'in' : null"
)
PASSWORD = "!!document.querySelector('input[type=password]')"
AFTER_PASSWORD = (
    "location.pathname.includes('mfa-challenge') ? 'mfa'"
    " : location.host === 'chatgpt.com' ? 'in' : null"
)
SUBMIT = """(() => { const b = [...document.querySelectorAll('button[type=submit]')]
  .find(b => /^(Continue|Continuer)$/i.test(b.innerText.trim())); if (b) b.click(); return !!b; })()"""
VISIBLE_INPUT = """(() => { const e = [...document.querySelectorAll('input')]
  .find(e => e.getClientRects().length > 0 && e.type !== 'hidden');
  return e ? (e.name ? `input[name="${e.name}"]` : '#' + e.id) : null; })()"""


class OpenAIError(Exception):
    pass


def where(tab):
    """The page path and its field names only: no values."""
    return tab.js(
        "location.host + location.pathname + ' | ' + document.title + ' | ' +"
        " [...document.querySelectorAll('input:not([type=hidden]),button')]"
        ".map(e => e.name || e.type).join(',')"
    )[:300]


def type_into(tab, selector, text):
    tab.js(f"document.querySelector({json.dumps(selector)}).focus()")
    tab.call("Input.insertText", text=text)


def login(tab, credentials, code, sleep=time.sleep):
    """A ChatGPT access token; logs in when the profile's session is gone."""
    tab.go(LOGIN, settle=5)
    # Cloudflare's check runs first: wait for the form or a live session.
    if tab.wait(READY, 90) == "in":
        return tab.js(SESSION)
    email, password = credentials()
    tab.js(
        "[...document.querySelectorAll('button')]"
        ".find(b => /Reject|Refuser|necessary/i.test(b.innerText))?.click()"
    )
    if not tab.js("!!document.querySelector('input[name=username]')"):
        raise OpenAIError(f"no login form (at {where(tab)})")
    type_into(tab, "input[name=username]", email)
    tab.js("document.querySelector('button[type=submit]').click()")
    if not tab.wait(PASSWORD, 60, settle=1):
        raise OpenAIError(f"no password step (at {where(tab)})")
    type_into(tab, "input[type=password]", password)
    sleep(1)
    tab.js(SUBMIT)
    if tab.wait(AFTER_PASSWORD, 60, settle=2) == "mfa":
        box = tab.wait(VISIBLE_INPUT, 30, settle=1)
        type_into(tab, box, code())
        sleep(1)
        tab.js(SUBMIT)
    tab.wait(f"location.host === 'chatgpt.com' && {SESSION}", 60, settle=0)
    token = tab.js(SESSION)
    if not token:
        raise OpenAIError(f"not logged in (at {where(tab)})")
    return token


def parse_row(href, text):
    """(number, paid date, account, id) of a paid invoice row, else None."""
    paid, number = PAID.search(text), NUMBER.search(text)
    parts = urllib.parse.urlparse(href).path.split("/")  # '', 'i', account, id
    if not (paid and number and len(parts) >= 4 and parts[1] == "i"):
        return None
    month = MONTHS.index(paid.group(1).lower()[:3]) + 1
    day = dt.date(int(paid.group(3)), month, int(paid.group(2)))
    return number.group(1), day, parts[2], parts[3]


@dataclass
class Doc:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    label: str
    pdf: str


def pdf_url(account, invoice):
    return f"https://pay.stripe.com/invoice/{account}/{invoice}/pdf?s=ap"


class OpenAI:
    """The woob-module surface woob_bills.collect() uses."""

    def __init__(self, tab, token, opener=urllib.request.urlopen):
        self.tab, self.token, self.opener = tab, token, opener

    def iter_subscription(self):
        return [SimpleNamespace(id="chatgpt")]

    def iter_documents(self, _sub):
        reply = self.tab.js(
            "fetch('/backend-api/payments/customer_portal', {headers:"
            f" {{Authorization: 'Bearer ' + {json.dumps(self.token)}}}}})"
            ".then(r => r.json()).then(j => j.url || null).catch(() => null)"
        )
        if not reply:
            raise OpenAIError("no billing portal session")
        self.tab.go(reply, settle=10)
        history = self.tab.js(
            "(document.querySelector('a[href*=\"/invoices\"]') || {}).href || null"
        )
        if not history:
            raise OpenAIError(f"no invoice history link (at {where(self.tab)})")
        self.tab.go(history, settle=10)
        docs = []
        for href, text in self.tab.js(ROWS) or []:
            row = parse_row(href, text)
            if row:
                number, day, account, invoice = row
                docs.append(
                    Doc(
                        number, day, f"ChatGPT Plus {number}", pdf_url(account, invoice)
                    )
                )
        return docs

    def download_document(self, doc):
        req = urllib.request.Request(doc.pdf, headers={"User-Agent": "Mozilla/5.0"})
        with self.opener(req, timeout=60) as r:
            data = r.read()
        return data if data[:4] == b"%PDF" else None


def main(env=os.environ, client=None):
    state = Path(env.get("PAPERLESS_OPENAI_STATE_DIR", "/var/lib/paperless-openai"))
    backend = wb.Backend(
        "openai", "openai", {}, "OpenAI", env.get("OPENAI_DOCUMENT_TYPE", "Facture")
    )
    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )
    browser = Browser(env["OPENAI_BROWSER"], state / "profile")
    try:

        def build(_backend):
            from ..vaultwarden.agents import open_agent

            agent = open_agent(env)
            item = env["OPENAI_VAULT_ITEM"]

            def code():
                secret = agent.totp_secret(item)
                if not secret:
                    raise OpenAIError(f"vault item {item!r} has no TOTP key")
                if int(time.time()) % 30 > 25:  # don't type a code about to expire
                    time.sleep(6)
                return totp(secret)

            tab = browser.tab()
            try:
                token = login(tab, lambda: agent.credentials(item)[:2], code)
            except NavigoError as exc:
                raise OpenAIError(str(exc)) from exc
            return OpenAI(tab, token)

        return wb.run(
            [backend],
            client,
            build,
            str(state / "sent.json"),
            dry=env.get("PAPERLESS_OPENAI_DRY") == "1",
        )
    finally:
        browser.close()


if __name__ == "__main__":
    sys.exit(main())
