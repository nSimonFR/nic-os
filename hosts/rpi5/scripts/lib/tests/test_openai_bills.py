"""paperless-openai: ChatGPT invoices from the Stripe billing portal."""

import datetime as dt

import pytest

from nicos_scripts.paperless import openai_bills as ob

HREF = (
    "https://invoice.stripe.com/i/acct_1ABC/live_XYZ?s=ap&summary_item=invoice_detail"
)
PAID = "ChatGPT Plus Subscription (per seat) Paid ABCD1234-0013 €23.00 EUR Paid Dec 16, 2026"


def test_paid_rows_give_number_date_and_the_stripe_pdf():
    assert ob.parse_row(HREF, PAID) == (
        "ABCD1234-0013",
        dt.date(2026, 12, 16),
        "acct_1ABC",
        "live_XYZ",
    )
    assert (
        ob.parse_row(
            HREF, "ChatGPT Plus Open ABCD1234-0014 €23.00 EUR Due Jan 16, 2027"
        )
        is None
    )
    assert (
        ob.pdf_url("acct_1ABC", "live_XYZ")
        == "https://pay.stripe.com/invoice/acct_1ABC/live_XYZ/pdf?s=ap"
    )


class FakeTab:
    def __init__(self, token=None, after=None, mfa=True):
        self.token, self.after, self.mfa = token, after, mfa
        self.typed, self.went, self.logged_in = [], [], False

    def go(self, url, settle=0):
        self.went.append(url)

    def call(self, method, **params):
        self.typed.append(params["text"])
        return {}

    def wait(self, expr, timeout=60, settle=3):
        if expr == ob.READY:
            return "in" if self.token else "form"
        if expr == ob.AFTER_PASSWORD:
            return "mfa" if self.mfa else "in"
        return self.js(expr)

    def js(self, expr):
        if expr == ob.SESSION:
            return self.token or (self.after if self.logged_in else None)
        if expr == "location.href":
            return (
                "https://auth.openai.com/mfa-challenge/x"
                if self.mfa
                else "https://chatgpt.com/"
            )
        if expr == ob.VISIBLE_INPUT:
            return 'input[name="code"]'
        if expr == ob.SUBMIT:
            if len(self.typed) == 3 or (not self.mfa and len(self.typed) == 2):
                self.logged_in = True
            return True
        if expr.startswith("!!"):
            return True
        return "where"


def test_a_live_session_skips_the_login():
    tab = FakeTab(token="t")
    assert (
        ob.login(
            tab,
            lambda: pytest.fail("no login"),
            lambda: pytest.fail("no code"),
            sleep=lambda s: None,
        )
        == "t"
    )


def test_login_types_email_password_then_the_authenticator_code():
    tab = FakeTab(after="t2")
    token = ob.login(
        tab, lambda: ("me@x", "pw"), lambda: "123456", sleep=lambda s: None
    )
    assert token == "t2" and tab.typed == ["me@x", "pw", "123456"]


def test_login_without_a_session_at_the_end_fails():
    with pytest.raises(ob.OpenAIError, match="not logged in"):
        ob.login(
            FakeTab(after=None),
            lambda: ("me@x", "pw"),
            lambda: "1",
            sleep=lambda s: None,
        )


class PortalTab:
    def __init__(self):
        self.went = []

    def go(self, url, settle=0):
        self.went.append(url)

    def js(self, expr):
        if "customer_portal" in expr:
            return "https://pay.openai.com/p/session?secret=s"
        if "/invoices" in expr:
            return "https://pay.openai.com/p/session/invoices?secret=s"
        if expr == ob.ROWS:
            return [[HREF, PAID], [HREF, "ChatGPT Plus Void ABCD1234-0004 €23.00 EUR"]]
        return "where"


class Reply:
    def __init__(self, data):
        self.data = data

    def read(self):
        return self.data

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def test_documents_come_from_the_portal_history_and_download_from_stripe():
    tab = PortalTab()
    got = []
    site = ob.OpenAI(
        tab,
        "tok",
        opener=lambda req, timeout: got.append(req.full_url) or Reply(b"%PDF-1.7"),
    )
    (doc,) = site.iter_documents(None)
    assert (doc.id, doc.date, doc.label) == (
        "ABCD1234-0013",
        dt.date(2026, 12, 16),
        "ChatGPT Plus ABCD1234-0013",
    )
    assert tab.went == [
        "https://pay.openai.com/p/session?secret=s",
        "https://pay.openai.com/p/session/invoices?secret=s",
    ]
    assert site.download_document(doc) == b"%PDF-1.7"
    assert got == [ob.pdf_url("acct_1ABC", "live_XYZ")]
