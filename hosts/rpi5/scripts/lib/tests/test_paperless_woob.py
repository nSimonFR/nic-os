"""paperless-woob: portal documents from woob modules into Paperless."""

import datetime as dt
import json

from test_paperless import FakePaperless

from nicos_scripts.paperless import woob_bills


class Obj:
    def __init__(self, **kw):
        self.__dict__.update(kw)


class FakeModule:
    def __init__(self, docs, fail=None):
        self.docs = docs
        self.fail = fail
        self.downloads = []

    def iter_subscription(self):
        if self.fail:
            raise self.fail
        yield Obj(id="line1")

    def iter_documents(self, sub):
        yield from self.docs

    def download_document(self, doc):
        self.downloads.append(doc.id)
        return b"%PDF-" + doc.id.encode()

    def download_document_pdf(self, doc):
        raise NotImplementedError


class BrowserIncorrectPassword(Exception):
    """Stands in for woob.exceptions.BrowserIncorrectPassword."""


def doc(id, day, **kw):
    return Obj(id=id, date=day, label="Facture", format="pdf", has_file=True, **kw)


def backend(**kw):
    base = {"name": "sosh", "module": "orange", "params": {"login": "x"}}
    return woob_bills.Backend.from_dict({**base, **kw})


def run(backends, modules, tmp_path, client=None, dry=False):
    client = client or FakePaperless()
    logs = []
    code = woob_bills.run(
        backends,
        client,
        lambda b: modules[b.name],
        tmp_path / "sent.json",
        log=logs.append,
        dry=dry,
    )
    return code, client, logs


def test_new_documents_are_uploaded_once_with_their_metadata(tmp_path):
    b = backend(correspondent="Sosh", document_type="Facture")
    mod = FakeModule([doc("f1", dt.date(2026, 11, 5))])
    code, client, _ = run([b], {"sosh": mod}, tmp_path)
    assert code == 0
    ((name, data, fields),) = client.uploads
    assert name == "2026-11-05 Sosh - Facture.pdf"
    assert data == b"%PDF-f1"
    f = dict(fields)
    assert f["created"] == "2026-11-05"
    assert f["title"] == "2026-11-05 Sosh - Facture"
    corr = client.by_name("/api/correspondents/")["Sosh"]
    assert f["correspondent"] == corr["id"]
    assert corr["matching_algorithm"] == 6
    assert f["document_type"] == client.by_name("/api/document_types/")["Facture"]["id"]
    no_ai = client.by_name("/api/tags/")["no-ai"]
    assert f["tags"] == no_ai["id"] and no_ai["matching_algorithm"] == 0

    code, client2, _ = run(
        [b], {"sosh": FakeModule([doc("f1", dt.date(2026, 11, 5))])}, tmp_path
    )
    assert client2.uploads == []
    assert json.loads((tmp_path / "sent.json").read_text()) == ["sosh:line1:f1"]


def test_old_and_fileless_documents_are_skipped(tmp_path):
    b = backend(since="2025-01-01")
    docs = [
        doc("old", dt.date(2024, 12, 31)),
        doc("nofile", dt.date(2026, 1, 1)),
        doc("new", dt.datetime(2026, 1, 2, 10, 0)),
    ]
    docs[1].has_file = False
    code, client, _ = run([b], {"sosh": FakeModule(docs)}, tmp_path)
    assert [u[0] for u in client.uploads] == ["2026-01-02 sosh - Facture.pdf"]
    assert dict(client.uploads[0][2])["correspondent"] is None


def test_a_failing_portal_does_not_stop_the_others_and_fails_the_run(tmp_path):
    bad = backend(name="bank", module="societegenerale")
    good = backend()
    modules = {
        "bank": FakeModule([], fail=BrowserIncorrectPassword("bad pass")),
        "sosh": FakeModule([doc("f1", dt.date(2026, 11, 5))]),
    }
    code, client, logs = run([bad, good], modules, tmp_path)
    assert code == 1
    assert len(client.uploads) == 1
    assert any("bank: needs you: BrowserIncorrectPassword" in line for line in logs)


def test_an_upload_error_keeps_what_was_already_sent(tmp_path):
    class Flaky(FakePaperless):
        def upload(self, filename, data, fields):
            if self.uploads:
                raise OSError("paperless down")
            return super().upload(filename, data, fields)

    b = backend()
    docs = [doc("f1", dt.date(2026, 1, 1)), doc("f2", dt.date(2026, 2, 1))]
    code, client, _ = run([b], {"sosh": FakeModule(docs)}, tmp_path, client=Flaky())
    assert code == 1
    assert json.loads((tmp_path / "sent.json").read_text()) == ["sosh:line1:f1"]


def test_nothing_new_never_calls_paperless(tmp_path):
    class Asleep(FakePaperless):
        def by_name(self, path):
            raise AssertionError("woke Paperless")

    b = backend(correspondent="Sosh", document_type="Facture")
    (tmp_path / "sent.json").write_text('["sosh:line1:f1"]')
    mod = FakeModule([doc("f1", dt.date(2026, 11, 5))])
    code, client, _ = run([b], {"sosh": mod}, tmp_path, client=Asleep())
    assert code == 0 and client.uploads == []


def test_dry_run_uploads_and_records_nothing(tmp_path):
    code, client, logs = run(
        [backend()],
        {"sosh": FakeModule([doc("f1", dt.date(2026, 1, 1))])},
        tmp_path,
        dry=True,
    )
    assert code == 0 and client.uploads == []
    assert not (tmp_path / "sent.json").exists()
    assert any("would upload" in line for line in logs)


def test_the_module_defaults_to_the_backend_name_and_params_are_strings():
    b = woob_bills.Backend.from_dict({"name": "ameli", "params": {"login": 123}})
    assert b.module == "ameli" and b.params == {"login": "123"}


def test_no_backend_configured_is_a_clean_noop(tmp_path):
    cfg = tmp_path / "woob.json"
    cfg.write_text('{"backends": []}')
    assert woob_bills.main({"PAPERLESS_WOOB_FILE": str(cfg)}) == 0
