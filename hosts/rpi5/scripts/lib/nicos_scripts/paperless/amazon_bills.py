"""paperless-amazon: Amazon invoice PDFs into Paperless through amazon-orders.

woob's amazon module still posts email and password on one page; amazon.fr now
asks for them on two (the `/ax/claim` step), so it can't log in. amazon-orders
(sign-in via amazon-auth) follows the current flow, types the authenticator
code from the vault item's TOTP key, and hands Amazon's JavaScript bot check to
a headless Chromium (Playwright).

Each order's invoice list holds an HTML order summary on every site and, on
the EU sites, the sellers' VAT invoices and credit notes as PDFs: only the
PDFs are uploaded. A recent order often has none yet, so the run looks back
AMAZON_LOOKBACK_DAYS (0 = no limit). Until a run has looked at every year
and succeeded (the `backfilled` file), runs look at every year. Orders are presented to
woob_bills.run() as one more backend: uploads, dedup (sent.json), the no-ai tag
and the exit code work as for woob.

The session (cookies) is kept in the state dir, so most runs skip the login.

Env: AMAZON_VAULT_ITEM, AMAZON_DOMAIN (amazon.fr), AMAZON_CORRESPONDENT,
AMAZON_DOCUMENT_TYPE, AMAZON_SINCE (YYYY-MM-DD), AMAZON_LOOKBACK_DAYS (90),
AMAZON_BROWSER (Chromium binary), PAPERLESS_AMAZON_STATE_DIR,
PAPERLESS_AMAZON_DRY=1, plus woob_bills' Paperless and vault variables.
"""

import datetime as dt
import os
import sys
from dataclasses import dataclass
from pathlib import Path

from . import woob_bills as wb

# Orders before this year are not asked for when nothing narrows the range.
FIRST_YEAR = 2010

JS_FORMS = [
    "amazonauth.contrib.browser.playwright.PlaywrightAcicForm",
    "amazonauth.contrib.browser.playwright.PlaywrightJSAuthForm",
]


@dataclass
class Invoice:
    """A woob Document, as far as woob_bills reads one."""

    id: str
    date: dt.date
    label: str
    source: object
    format: str = "pdf"
    has_file: bool = True


@dataclass
class Subscription:
    id: str = "orders"


def label_of(order_number, name, credit_note):
    """`Facture 405-…`, `Facture 2 405-…`, `Avoir 405-…`; Amazon numbers a
    second document "Invoice 2" (in the site's language)."""
    suffix = name.rsplit(" ", 1)[-1]
    number = f" {suffix}" if suffix.isdigit() and suffix != "1" else ""
    kind = "Avoir" if credit_note else "Facture"
    return f"{kind}{number} {order_number}"


class Orders:
    """The woob-module surface woob_bills.collect() uses, over amazon-orders."""

    def __init__(self, orders_api, since, today):
        self.api = orders_api
        self.since = since
        self.today = today

    def iter_subscription(self):
        return [Subscription()]

    def iter_documents(self, _sub):
        first = self.since.year if self.since else FIRST_YEAR
        for year in range(self.today.year, first - 1, -1):
            for order in self.api.get_orders(year=year):
                day = order.order_placed_date
                if self.since and day and day < self.since:
                    continue
                invoices = self.api.get_invoices(order.order_number)
                for n, inv in enumerate(invoices):
                    if (inv.format or "").lower() != "pdf":
                        continue
                    name = inv.name or f"Invoice {n}"
                    yield Invoice(
                        id=f"{order.order_number}:{name}",
                        date=day,
                        label=label_of(order.order_number, name, inv.is_credit_note),
                        source=inv,
                    )

    def download_document(self, doc):
        return self.api.download_invoice(doc.source)


def cutoff(env, today, first_run=False):
    """The oldest order date to look at, or None for every order."""
    dates = []
    if env.get("AMAZON_SINCE"):
        dates.append(dt.date.fromisoformat(env["AMAZON_SINCE"]))
    days = int(env.get("AMAZON_LOOKBACK_DAYS", "90"))
    if days > 0 and not first_run:
        dates.append(today - dt.timedelta(days=days))
    return max(dates) if dates else None


def backend(env, since):
    return wb.Backend(
        name="amazon",
        module="amazon-orders",
        params={},
        correspondent=env.get("AMAZON_CORRESPONDENT", "Amazon"),
        document_type=env.get("AMAZON_DOCUMENT_TYPE", ""),
        since=since,
    )


def vault_login(env, opener=None):
    """(email, password, TOTP key or None) from the vault item."""
    from ..vaultwarden.agents import open_agent

    agent = open_agent(env, opener)
    item = env["AMAZON_VAULT_ITEM"]
    user, password = agent.credentials(item)
    if not (user and password):
        raise ValueError("Amazon vault item has no username or password")
    return user, password, agent.totp_secret(item)


def amazon_orders(env, state_dir, login):
    """A logged-in amazonorders.AmazonOrders (imported here: the library and
    Playwright are only in the unit's Python)."""
    from amazonorders.conf import AmazonOrdersConfig
    from amazonorders.orders import AmazonOrders
    from amazonorders.session import AmazonSession

    data = {
        "domain": env.get("AMAZON_DOMAIN", "amazon.fr"),
        "output_dir": str(state_dir / "out"),
        "cookie_jar_path": str(state_dir / "cookies.json"),
        "auth_forms_classes": JS_FORMS,
        # Old orders' cards lack fields the library calls required (grand
        # total); only the invoices matter here.
        "warn_on_missing_required_field": True,
    }
    if env.get("AMAZON_BROWSER"):
        data["browser_executable_path"] = env["AMAZON_BROWSER"]
    config = AmazonOrdersConfig(config_path=str(state_dir / "config.yml"), data=data)
    user, password, totp = login(env)
    session = AmazonSession(user, password, config=config, otp_secret_key=totp)
    session.login()
    return AmazonOrders(session)


def main(env=None, client=None, connect=amazon_orders, login=vault_login, today=None):
    env = os.environ if env is None else env
    state_dir = Path(env.get("PAPERLESS_AMAZON_STATE_DIR", "/var/lib/paperless-amazon"))
    today = today or dt.date.today()
    backfilled = state_dir / "backfilled"
    since = cutoff(env, today, first_run=not backfilled.exists())
    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )
    dry = env.get("PAPERLESS_AMAZON_DRY") == "1"
    rc = wb.run(
        [backend(env, since)],
        client,
        lambda _b: Orders(connect(env, state_dir, login), since, today),
        str(state_dir / "sent.json"),
        dry=dry,
    )
    if rc == 0 and not dry and not backfilled.exists():
        backfilled.touch()
    return rc


if __name__ == "__main__":
    sys.exit(main())
