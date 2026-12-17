"""paperless-sfr: RED by SFR bills from the bills page, keyed on their date."""

import pytest

from nicos_scripts.paperless import sfr_bills as sb

URL = sb.SITE + "/facture-fixe/telecharger/facture/123-{}.pdf?type=detail"


class FakeTab:
    def __init__(self, url, rows=(), login_form=False):
        self.url, self.rows, self.login_form = url, list(rows), login_form
        self.typed, self.more = [], 2

    def go(self, url, settle=0):
        pass

    def call(self, method, **params):
        self.typed.append(params["text"])
        return {}

    def js(self, expr):
        if expr == sb.MORE:
            self.more -= 1
            return self.more > 0
        if expr == sb.ROWS:
            return self.rows
        if "input#username" in expr and expr.startswith("!!"):
            return self.login_form
        if expr == "location.href":
            return self.url
        return "where"


def test_bills_are_keyed_on_their_date(monkeypatch):
    monkeypatch.setattr(sb.time, "sleep", lambda s: None)
    tab = FakeTab(
        sb.BILLS,
        rows=[
            [URL.format(0), ["25/11/2026", "18/11/2026"]],
            [URL.format(12), ["18/11/2025"]],
            [URL.format(99), []],
        ],
    )
    docs = list(sb.Sfr(tab).iter_documents(None))
    assert [(d.id, d.url) for d in docs] == [
        ("2026-11-18", URL.format(0)),
        ("2025-11-18", URL.format(12)),
    ]


def test_login_types_the_vault_login_once_then_needs_the_bills_page(monkeypatch):
    monkeypatch.setattr(sb.time, "sleep", lambda s: None)
    tab = FakeTab(sb.BILLS + "?x", login_form=True)
    sb.login(tab, lambda: ("me", "pw"))
    assert tab.typed == ["me", "pw"]
    with pytest.raises(sb.SfrError, match="no bills page"):
        sb.login(
            FakeTab("https://www.sfr.fr/auth/realms/sfr/otp"), lambda: ("me", "pw")
        )
