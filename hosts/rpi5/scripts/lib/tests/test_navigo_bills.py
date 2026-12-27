"""paperless-navigo: the Navigo site driven over DevTools, into woob_bills."""

import base64
import datetime as dt
import json

import pytest

from nicos_scripts.paperless import navigo_bills as nv

CARD = nv.CARD


class FakeTab:
    """Scripted page: `states` is what STATE reads, in order; `pages` maps a
    URL to its links; `fetches` answers document requests in order."""

    def __init__(self, states=(), pages=None, fetches=(), rows=None):
        self.states = list(states)
        self.pages = pages or {}
        self.fetches = list(fetches)
        self.rows = rows or []
        self.url = ""
        self.scripts = []

    def go(self, url, settle=0):
        self.url = url

    def wait(self, expression, timeout=60, settle=0):
        assert expression == nv.STATE
        return self.states.pop(0)

    def js(self, expression):
        self.scripts.append(expression)
        if "a => a.href)" in expression:
            return self.pages.get(self.url, [])
        if "innerText])" in expression:
            return self.rows
        if "fetch(" in expression:
            return self.fetches.pop(0)
        if "location.origin" in expression:
            return "where"
        return ""


def answer(status, data=b""):
    return json.dumps({"status": status, "b64": base64.b64encode(data).decode()})


def test_last_months_cross_the_year_newest_first():
    assert nv.last_months(dt.date(2026, 2, 10), 3) == [
        (2026, 1),
        (2025, 12),
        (2025, 11),
    ]


def test_attestations_ask_one_month_each():
    docs = list(nv.attestation_docs(dt.date(2026, 12, 16), 2))
    assert [d.id for d in docs] == ["attestation-2026-11", "attestation-2026-10"]
    assert docs[0].date == dt.date(2026, 11, 1)
    assert docs[0].form == {
        "attestation[type]": "monthly",
        "attestation[moisDebut]": "11",
        "attestation[moisFin]": "11",
        "attestation[anneeDebut]": "2026",
        "attestation[anneeFin]": "2026",
    }


def test_a_pdf_is_returned_and_a_500_or_html_is_not():
    tab = FakeTab(
        fetches=[
            answer(200, b"%PDF-1.4 x"),
            answer(500, b"oops"),
            answer(200, b"<html>"),
        ]
    )
    assert nv.pdf_of(tab, "u") == b"%PDF-1.4 x"
    assert nv.pdf_of(tab, "u") is None
    assert nv.pdf_of(tab, "u") is None


def test_a_hung_request_is_asked_twice_then_given_up():
    tab = FakeTab(fetches=[answer(0), answer(200, b"%PDF-ok")])
    assert nv.pdf_of(tab, "u") == b"%PDF-ok"
    tab = FakeTab(fetches=[answer(0), answer(0)])
    with pytest.raises(nv.BrowserError, match="no answer"):
        nv.pdf_of(tab, "u")


def test_invoice_dates_from_the_row_or_the_link():
    assert nv.invoice_date("Facture du 05/11/2026 12,40 €", "x") == dt.date(2026, 11, 5)
    assert nv.invoice_date("", f"{CARD}/facture/2026-10-31.pdf") == dt.date(
        2026, 10, 31
    )
    assert nv.invoice_date("nothing", "x") is None


def test_contracts_and_their_documents():
    pages = {
        f"{CARD}/espace_client/": [
            f"{CARD}/espace_client/detail/111",
            f"{CARD}/espace_client/detail/222",
        ],
        f"{CARD}/espace_client/detail/111": [f"{CARD}/attestation/111"],
        f"{CARD}/espace_client/detail/222": [
            f"{CARD}/facturation/222",
            f"{CARD}/222/contrat_ppay.pdf",
        ],
    }
    rows = [
        [f"{CARD}/uploads/documents/explication.pdf", "help"],
        [f"{CARD}/222/contrat_ppay.pdf", "contrat"],
        [f"{CARD}/facturation/222/9877/pdf", "Facture du 03/11/2026"],
        [f"{CARD}/facturation/222", "history"],
        [f"{CARD}/facturation/222/telecharger/9876.pdf", "Facture du 03/12/2026"],
    ]
    site = nv.Navigo(FakeTab(pages=pages, rows=rows), dt.date(2026, 12, 16), 1)
    contracts = site.iter_subscription()
    assert [(c.id, bool(c.attestation), bool(c.invoices)) for c in contracts] == [
        ("111", True, False),
        ("222", False, True),
    ]
    assert [d.id for d in site.iter_documents(contracts[0])] == ["attestation-2026-11"]
    invs = list(site.iter_documents(contracts[1]))
    assert [(d.id, d.date, d.type) for d in invs] == [
        ("invoice-facturation/222/9877/pdf", dt.date(2026, 11, 3), "bill"),
        ("invoice-facturation/222/telecharger/9876.pdf", dt.date(2026, 12, 3), "bill"),
    ]


def test_invoices_get_the_invoice_type():
    b = nv.backend(
        {
            "NAVIGO_ATTESTATION_TYPE": "Document administratif",
            "NAVIGO_INVOICE_TYPE": "Facture",
        }
    )
    assert b.document_type == "Document administratif"
    assert b.types == {"bill": "Facture"}


def test_a_live_session_needs_no_login():
    tab = FakeTab(states=["in"])
    nv.login(tab, lambda: pytest.fail("no vault"), lambda since: pytest.fail("no code"))


def test_a_trusted_device_logs_in_with_the_password_only():
    tab = FakeTab(states=["login", "in"])
    nv.login(
        tab, lambda: ("me@example.com", "pw"), lambda since: pytest.fail("no code")
    )
    assert any('"me@example.com"' in s for s in tab.scripts)


def test_a_new_device_types_the_mailed_code_and_trusts_itself():
    tab = FakeTab(states=["login", "code", "in"])
    nv.login(tab, lambda: ("u", "p"), lambda since: "654321", now=lambda: 1000)
    code_script = next(s for s in tab.scripts if '"654321"' in s)
    assert "trustedDevice" in code_script and "bt-valider" in code_script


def test_a_refused_password_or_a_missing_code_fails():
    with pytest.raises(nv.NavigoError, match="refused"):
        nv.login(FakeTab(states=["login", "login"]), lambda: ("u", "p"), lambda s: "1")
    with pytest.raises(nv.NavigoError, match="never arrived"):
        nv.login(FakeTab(states=["login", "code"]), lambda: ("u", "p"), lambda s: None)
    with pytest.raises(nv.NavigoError, match="no client space"):
        nv.login(FakeTab(states=[None]), lambda: ("u", "p"), lambda s: None)
