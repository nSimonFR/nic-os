"""paperless-amazon: amazon-orders' invoice PDFs into Paperless."""

import datetime as dt
import json
from types import SimpleNamespace

from test_paperless import FakePaperless

from nicos_scripts.paperless import amazon_bills

TODAY = dt.date(2026, 12, 15)


def inv(name, fmt="pdf", credit_note=False):
    """amazonorders.entity.invoice.Invoice's fields."""
    return SimpleNamespace(name=name, format=fmt, is_credit_note=credit_note)


class FakeOrders:
    """amazonorders.AmazonOrders: orders per year, invoices per order."""

    def __init__(self, orders):
        self.orders = orders  # {order_number: (date, [invoices])}
        self.years = []

    def get_orders(self, year):
        self.years.append(year)
        return [
            SimpleNamespace(order_number=n, order_placed_date=d)
            for n, (d, _) in self.orders.items()
            if d.year == year
        ]

    def get_invoices(self, order_number):
        return self.orders[order_number][1]

    def download_invoice(self, invoice):
        return b"%PDF-" + invoice.name.encode()


ORDERS = {
    "405-1": (
        dt.date(2026, 12, 2),
        [inv("Printable Order Summary", "html"), inv("Invoice 1"), inv("Invoice 2")],
    ),
    "405-2": (dt.date(2026, 12, 13), [inv("Printable Order Summary", "html")]),
    "405-3": (
        dt.date(2026, 10, 25),
        [inv("Invoice"), inv("Credit note", credit_note=True)],
    ),
    "171-9": (dt.date(2024, 3, 1), [inv("Invoice")]),
}


def run(tmp_path, api, **env):
    client = FakePaperless()
    e = {
        "PAPERLESS_AMAZON_STATE_DIR": str(tmp_path),
        "AMAZON_DOCUMENT_TYPE": "Facture",
        **env,
    }
    rc = amazon_bills.main(e, client, connect=lambda *_: api, today=TODAY)
    return rc, client


def test_uploads_pdf_invoices_in_the_lookback_once(tmp_path):
    (tmp_path / "backfilled").touch()
    api = FakeOrders(ORDERS)
    rc, client = run(tmp_path, api)
    assert rc == 0
    assert [u[0] for u in client.uploads] == [
        "2026-12-02 Amazon - Facture 405-1.pdf",
        "2026-12-02 Amazon - Facture 2 405-1.pdf",
        "2026-10-25 Amazon - Facture 405-3.pdf",
        "2026-10-25 Amazon - Avoir 405-3.pdf",
    ]
    fields = dict(client.uploads[0][2])
    assert fields["created"] == "2026-12-02"
    assert fields["correspondent"] is not None and fields["document_type"] is not None
    assert api.years == [2026]  # 90 days back stays in this year
    assert "amazon:orders:405-1:Invoice 2" in json.loads(
        (tmp_path / "sent.json").read_text()
    )
    # Next run: nothing new.
    _, again = run(tmp_path, FakeOrders(ORDERS))
    assert again.uploads == []


def test_first_run_backfills_every_year(tmp_path):
    api = FakeOrders(ORDERS)
    _, client = run(tmp_path, api)
    assert len(client.uploads) == 5
    assert api.years == list(range(2026, amazon_bills.FIRST_YEAR - 1, -1))
    # Once that succeeded, runs only look back 90 days.
    again = FakeOrders(ORDERS)
    run(tmp_path, again)
    assert again.years == [2026]


def test_since_narrows_the_backfill(tmp_path):
    api = FakeOrders(ORDERS)
    _, client = run(tmp_path, api, AMAZON_SINCE="2026-11-01")
    assert [u[0][:10] for u in client.uploads] == ["2026-12-02", "2026-12-02"]
    assert api.years == [2026]


def test_failed_login_fails_the_run(tmp_path, capsys):
    def connect(*_):
        raise RuntimeError("sign-in refused")

    client = FakePaperless()
    e = {"PAPERLESS_AMAZON_STATE_DIR": str(tmp_path)}
    assert amazon_bills.main(e, client, connect=connect, today=TODAY) == 1
    assert client.uploads == []
    assert "amazon: failed: RuntimeError" in capsys.readouterr().out
    assert not (tmp_path / "backfilled").exists()  # the next run backfills again
