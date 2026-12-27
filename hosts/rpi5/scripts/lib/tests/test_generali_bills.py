"""paperless-generali: letter rows, and the login with its mailed code."""

import datetime as dt

import pytest

from nicos_scripts.paperless import generali_bills as gb

AVENANT = (
    "javascript:OpenWin('/b2b2c/epargne/CoeVisAve?numAvenant=2&date=30%2F04%2F2025"
    "&typeAvenant=Conditions Particulières','Avenant',800,600);"
)
RELSIT = "javascript:OpenWin('/b2b2c/epargne/CoeRelSit?time=1','impression',600,600);"
YEARLY = "javascript:creerPageExterne('/b2b2c/transaction/TraSuiTra?task=VoirPdf&preuve=1','x',800,600);"
IFI = "javascript:creerPageExterne('/b2b2c/transaction/TraSuiTra?task=VoirPdf&preuve=2','y',800,600);"


def test_rows_give_kind_date_and_path_and_skip_todays_statement():
    assert gb.parse_row("30/04/2025 Conditions Particulières", AVENANT)[:2] == (
        "avenant",
        dt.date(2025, 4, 30),
    )
    assert (
        gb.parse_row("17/12/2026 Relevé de situation en date d'aujourd'hui", RELSIT)
        is None
    )
    kind, day, path = gb.parse_row("2025 décembre 2025", YEARLY)
    assert (kind, day) == ("releve", dt.date(2025, 12, 31))
    assert path == "/b2b2c/transaction/TraSuiTra?task=VoirPdf&preuve=1"
    assert gb.parse_row("2026 juin 2026", YEARLY)[1] == dt.date(2026, 6, 30)
    assert gb.parse_row("20/04/2026 Impôt sur la fortune immobilière", IFI)[:2] == (
        "ifi",
        dt.date(2026, 4, 20),
    )
    assert gb.parse_row("Relevé", YEARLY) is None


class FakeTab:
    def __init__(self, states, rows=()):
        self.states, self.rows = list(states), list(rows)
        self.typed, self.ran, self.went = [], [], []

    def go(self, url, settle=0):
        self.went.append(url)

    def call(self, method, **params):
        self.typed.append(params["text"])
        return {}

    def wait(self, expr, timeout=60, settle=3):
        if expr == gb.SOLVED:
            return True
        state = self.states.pop(0)
        if state == "navigating":
            raise gb.BrowserError("page script failed")
        return state

    def js(self, expr):
        self.ran.append(expr)
        if "loginSaisi" in expr and expr.startswith("!!"):
            return True
        if expr == gb.ROWS:
            return self.rows
        if expr == gb.CONTRACTS:
            return [
                "https://x/b2b2c/entreesite/EntAccCli?task=DetailContrat&numContrat=1"
            ]
        return "where"


def test_login_asks_the_code_by_mail_after_the_resend_delay():
    slept, asked = [], []
    tab = FakeTab(["navigating", "code", "in"])

    def read_code(since):
        asked.append(since)
        return "123456"

    gb.login(tab, lambda: ("me", "pw"), read_code, now=lambda: 1000, sleep=slept.append)
    assert tab.typed == ["me", "pw", "123456"]
    assert gb.RESEND_AFTER in slept and asked == [995]
    resend = next(i for i, e in enumerate(tab.ran) if "RenvoyerCodeOTP" in e)
    email = next(i for i, e in enumerate(tab.ran) if "sendCodeOtpBySms_false" in e)
    assert (
        email < resend < next(i for i, e in enumerate(tab.ran) if "ValiderCodeOTP" in e)
    )


def test_login_fails_on_a_refused_password_or_a_missing_code():
    with pytest.raises(gb.GeneraliError, match="refused"):
        gb.login(
            FakeTab(["refused"]),
            lambda: ("me", "pw"),
            lambda s: "1",
            sleep=lambda s: None,
        )
    with pytest.raises(gb.GeneraliError, match="no code"):
        gb.login(
            FakeTab(["code"]),
            lambda: ("me", "pw"),
            lambda s: None,
            sleep=lambda s: None,
        )


def test_documents_are_keyed_on_kind_and_date():
    tab = FakeTab(
        [],
        rows=[
            ["30/04/2025 Conditions Particulières", AVENANT],
            ["17/12/2026 Relevé de situation en date d'aujourd'hui", RELSIT],
            ["2025 décembre 2025", YEARLY],
            ["20/04/2026 Impôt sur la fortune immobilière", IFI],
            ["20/04/2026 Impôt sur la fortune immobilière", IFI],
        ],
    )
    site = gb.Generali(tab)
    (sub,) = site.iter_subscription()
    docs = site.iter_documents(sub)
    assert [(d.id, d.label, d.type) for d in docs] == [
        ("avenant-2025-04-30", "Conditions Particulières", "avenant"),
        ("releve-2025-12-31", "Relevé de situation 12-2025", "releve"),
        ("ifi-2026-04-20", "Impôt sur la fortune immobilière", "ifi"),
    ]
    assert tab.went == [sub.url, gb.LETTERS]
    assert docs[1].url == gb.SITE + "/b2b2c/transaction/TraSuiTra?task=VoirPdf&preuve=1"


def test_an_amendment_viewer_is_followed_to_its_pdf(monkeypatch):
    got = []

    def pdf_of(tab, url):
        got.append(url)
        return None if "CoeVisAve" in url else b"%PDF-1.4"

    monkeypatch.setattr(gb, "pdf_of", pdf_of)
    tab = FakeTab([])
    tab.js = lambda expr: "VisPdf?id=3" if expr.startswith(gb.EMBEDDED) else None
    doc = gb.Doc(
        "avenant-x",
        dt.date(2025, 4, 30),
        gb.SITE + "/b2b2c/epargne/CoeVisAve?n=2",
        "CP",
        "avenant",
    )
    assert gb.Generali(tab).download_document(doc) == b"%PDF-1.4"
    assert got[1] == gb.SITE + "/b2b2c/epargne/VisPdf?id=3"
