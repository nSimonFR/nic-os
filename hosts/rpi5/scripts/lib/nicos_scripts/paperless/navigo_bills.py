"""paperless-navigo: Navigo attestations and Liberté+ invoices into Paperless.

There is no API and no woob module. Cloudflare in front of the IDFM login
blocks plain HTTP and headless Chromium, but not a normal Chromium on a
virtual X display: the run starts one (NAVIGO_BROWSER, under xvfb-run) and
drives it over the DevTools protocol.

The Chromium profile lives in the state dir. The login ticks "trusted device",
so for about six months a run needs only the session or the vault password;
after that IDFM mails a code, read from Gmail by mail_otp.

What it uploads, per contract of the account (`/espace_client/detail/<id>`):
- a pass with `/attestation/<id>`: the monthly attestation of each of the
  last NAVIGO_MONTHS months (a month without a pass answers 500: skipped).
  The annual form refuses a monthly pass, and so does a multi-month range;
- Liberté+ (`/facturation/<id>`): every invoice PDF the history page links.

Uploads, dedup (sent.json), the no-ai tag and the exit code are woob_bills.run().

Env: NAVIGO_VAULT_ITEM, NAVIGO_BROWSER (command line up to the Chromium
binary), NAVIGO_CORRESPONDENT, NAVIGO_ATTESTATION_TYPE, NAVIGO_INVOICE_TYPE,
NAVIGO_MONTHS (3), NAVIGO_BACKFILL_MONTHS (24, until a run succeeds),
PAPERLESS_NAVIGO_STATE_DIR, PAPERLESS_NAVIGO_DRY=1,
mail_otp's Gmail variables, plus woob_bills' Paperless and vault variables.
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

from . import mail_otp
from . import woob_bills as wb
from .cdp import Browser, BrowserError, pdf_of

CARD = "https://www.jegeremacartenavigo.iledefrance-mobilites.fr"


SET_VALUE = """(el, v) => {
  Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, v);
  el.dispatchEvent(new Event('input', {bubbles: true}));
  el.dispatchEvent(new Event('change', {bubbles: true}));
}"""


class NavigoError(BrowserError):
    pass


# Which page the browser is on: "login", "code", "in" (client space) or null.
# The SSO hops in between carry a password field too: the login form is the
# one with Keycloak's submit button (#kc-login, or name=login).
STATE = (
    "document.querySelector('input[name=connectMailOtp]') ? 'code'"
    " : document.querySelector('input[name=username]')"
    " && document.querySelector('input[name=password]')"
    " && document.querySelector('#kc-login,[name=login]') ? 'login'"
    f" : location.href.startsWith('{CARD}/espace_client') ? 'in' : null"
)


def login(tab, credentials, read_code, now=time.time):
    """Reach the card site's client space, logging in when it asks."""
    tab.go(f"{CARD}/espace_client/", settle=10)
    state = tab.wait(STATE, 60)
    if state == "login":
        user, password = credentials()
        sent = int(now())
        tab.js(
            f"""(() => {{ const set = {SET_VALUE};
              set(document.querySelector('input[name=username]'), {json.dumps(user)});
              set(document.querySelector('input[name=password]'), {json.dumps(password)});
              document.querySelector('#kc-login,[name=login]').click(); }})()"""
        )
        time.sleep(5)
        state = tab.wait(STATE, 90)
        if state == "login":
            raise NavigoError("IDFM refused the vault login")
        if state == "code":
            code = read_code(sent)
            if not code:
                raise NavigoError("IDFM's login code never arrived")
            # The form's first submit button is "Renvoyer un code" (resend):
            # click the confirm one (bt-valider in the French page).
            missing = tab.js(
                f"""(() => {{ const set = {SET_VALUE};
                  const el = document.querySelector('input[name=connectMailOtp]');
                  set(el, {json.dumps(code)});
                  const trust = document.querySelector('[name=trustedDevice]');
                  if (trust && trust.type === 'checkbox' && !trust.checked) trust.click();
                  const form = el.form || document;
                  const buttons = [...form.querySelectorAll('button,input[type=submit]')];
                  const label = b => `${{b.name || b.id}} ${{b.innerText || b.value || ''}}`;
                  const ok = form.querySelector('[name=bt-valider],#bt-valider')
                    || buttons.find(b => b.type === 'submit'
                         && !/renvoy|resend|again|nouveau code|new code/i.test(label(b)));
                  if (!ok) return buttons.map(label).join(',') || 'no button';
                  ok.click(); return ''; }})()"""
            )
            if missing:
                raise NavigoError(
                    f"no confirm button on the code page ({missing[:200]})"
                )
            time.sleep(10)
            tab.go(f"{CARD}/espace_client/", settle=10)
            state = tab.wait(STATE, 60)
    if state != "in":
        # Field names and the heading only: no values, no account details.
        where = tab.js(
            "location.origin + location.pathname + ' | ' + document.title + ' | ' +"
            " [...document.querySelectorAll('input:not([type=hidden]),button')]"
            ".map(e => e.name || e.id || e.type).join(',') + ' | ' +"
            " ((document.querySelector('h1,h2,#kc-page-title') || {}).innerText || '').trim()"
        )
        raise NavigoError(f"no client space after login (state {state}, at {where})")


def links(tab, pattern):
    """The page's link targets (absolute) matching a regex, in page order."""
    hrefs = tab.js("[...document.querySelectorAll('a[href]')].map(a => a.href)") or []
    seen, out = set(), []
    for h in hrefs:
        if re.search(pattern, h) and h not in seen:
            seen.add(h)
            out.append(h)
    return out


def last_months(today, n):
    """The n months before today's, newest first, as (year, month)."""
    year, month = today.year, today.month
    out = []
    for _ in range(n):
        month -= 1
        if month == 0:
            year, month = year - 1, 12
        out.append((year, month))
    return out


@dataclass
class Doc:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    label: str
    url: str
    form: dict | None = None
    type: str = "certificate"  # woob's DocumentTypes value, for Backend.types
    format: str = "pdf"
    has_file: bool = True


@dataclass
class Contract:
    id: str
    attestation: str = ""  # its attestation page, when it is a pass
    invoices: str = ""  # its invoice history page, when it is Liberté+


def attestation_docs(today, months):
    url = f"{CARD}/attestation/attestation.pdf"
    for year, month in last_months(today, months):
        yield Doc(
            id=f"attestation-{year}-{month:02d}",
            date=dt.date(year, month, 1),
            label=f"Attestation Navigo {month:02d}/{year}",
            url=url,
            form={
                "attestation[type]": "monthly",
                "attestation[moisDebut]": str(month),
                "attestation[moisFin]": str(month),
                "attestation[anneeDebut]": str(year),
                "attestation[anneeFin]": str(year),
            },
        )


# Not invoices: the site's help PDFs (/uploads/), the contract and mandate.
NOT_INVOICE = ("/uploads/", "contrat_", "mandat_")


def is_invoice(href, contract_id):
    """A document under the contract's invoice history, or a facture PDF."""
    path = urllib.parse.urlparse(href).path.rstrip("/")
    if any(s in path for s in NOT_INVOICE):
        return False
    under = path.startswith(f"/facturation/{contract_id}/")
    return under or (path.lower().endswith(".pdf") and "factur" in path.lower())


def invoice_id(href):
    """The whole path and query: the last segment alone may repeat (…/pdf)."""
    u = urllib.parse.urlparse(href)
    return "invoice-" + (u.path + (f"?{u.query}" if u.query else "")).strip("/")


def invoice_date(text, url):
    m = re.search(r"(\d{2})/(\d{2})/(\d{4})", text or "") or re.search(
        r"(\d{4})-(\d{2})-(\d{2})", url
    )
    if not m:
        return None
    a, b, c = m.groups()
    try:
        return (
            dt.date(int(c), int(b), int(a))
            if len(a) == 2
            else dt.date(int(a), int(b), int(c))
        )
    except ValueError:
        return None


class Navigo:
    """The woob-module surface woob_bills.collect() uses, over the browser."""

    def __init__(self, tab, today, months):
        self.tab = tab
        self.today = today
        self.months = months

    def iter_subscription(self):
        self.tab.go(f"{CARD}/espace_client/")
        ids = []
        for h in links(self.tab, r"/espace_client/detail/\d+"):
            ids.append(re.search(r"/detail/(\d+)", h).group(1))
        contracts = []
        for cid in ids:
            self.tab.go(f"{CARD}/espace_client/detail/{cid}")
            att = links(self.tab, rf"/attestation/{cid}\b")
            inv = links(self.tab, rf"/facturation/{cid}\b")
            contracts.append(
                Contract(cid, att[0] if att else "", inv[0] if inv else "")
            )
        return contracts

    def iter_documents(self, contract):
        if contract.attestation:
            # The form's CSRF token is on the attestation page.
            self.tab.go(contract.attestation)
            yield from attestation_docs(self.today, self.months)
        if contract.invoices:
            self.tab.go(contract.invoices)
            rows = (
                self.tab.js(
                    "[...document.querySelectorAll('a[href]')].map(a => "
                    "[a.href, (a.closest('tr,li,article,div') || a).innerText])"
                )
                or []
            )
            for href, text in rows:
                if not is_invoice(href, contract.id):
                    continue
                day = invoice_date(text, href)
                yield Doc(
                    id=invoice_id(href),
                    date=day,
                    label=f"Facture Navigo Liberté+ {day:%m/%Y}"
                    if day
                    else "Facture Navigo Liberté+",
                    url=href,
                    type="bill",
                )

    def download_document(self, doc):
        # collect() downloads each document as it is yielded, so the tab is
        # still on the page (and form token) it came from.
        return pdf_of(self.tab, doc.url, doc.form)


def backend(env):
    invoice = env.get("NAVIGO_INVOICE_TYPE", "")
    return wb.Backend(
        name="navigo",
        module="navigo",
        params={},
        correspondent=env.get("NAVIGO_CORRESPONDENT", "Île-de-France Mobilités"),
        document_type=env.get("NAVIGO_ATTESTATION_TYPE", ""),
        types={"bill": invoice} if invoice else {},
    )


def main(env=None, client=None, today=None):
    env = os.environ if env is None else env
    state_dir = Path(env.get("PAPERLESS_NAVIGO_STATE_DIR", "/var/lib/paperless-navigo"))
    today = today or dt.date.today()
    # Until a run has succeeded (`backfilled`), runs go back further.
    backfilled = state_dir / "backfilled"
    if backfilled.exists():
        months = int(env.get("NAVIGO_MONTHS", "3"))
    else:
        months = int(env.get("NAVIGO_BACKFILL_MONTHS", "24"))
    if client is None:
        client = wb.Paperless.from_env(env)
    browser = Browser(env["NAVIGO_BROWSER"], state_dir / "profile")
    try:

        def build(_backend):
            tab = browser.tab()
            login(
                tab,
                lambda: wb.vault_login(env, "NAVIGO_VAULT_ITEM"),
                lambda since: mail_otp.read_code("idfm", since, env),
            )
            return Navigo(tab, today, months)

        dry = env.get("PAPERLESS_NAVIGO_DRY") == "1"
        rc = wb.run(
            [backend(env)], client, build, str(state_dir / "sent.json"), dry=dry
        )
        if rc == 0 and not dry:
            backfilled.touch()
        return rc
    finally:
        browser.close()


if __name__ == "__main__":
    sys.exit(main())
