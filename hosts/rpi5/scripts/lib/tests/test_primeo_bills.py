"""paperless-primeo: Primeo Énergie documents over its JSON API."""

import json

from test_paperless import FakePaperless

from nicos_scripts.paperless import primeo_bills as pb

# 2026-11-17 12:00 Paris, in ms
NOV17 = 1_794_913_200_000
FILES = [
    {
        "ouid": "b1",
        "fileName": "F0001.pdf",
        "functionalDate": NOV17,
        "characteristics": {"type": "BILL"},
    },
    {
        "ouid": "c1",
        "fileName": "C0001.pdf",
        "functionalDate": NOV17,
        "characteristics": {"type": "CREDIT_NOTE"},
    },
    {
        "ouid": "k1",
        "fileName": "contrat.pdf",
        "dateTimeCreate": NOV17,
        "characteristics": {"type": "CONTRACT"},
    },
    {
        "ouid": "x1",
        "fileName": "other.pdf",
        "functionalDate": NOV17,
        "characteristics": {"type": "UNKNOWN"},
    },
]


def api(calls, login=""):
    def call(path, token=None, body=None):
        calls.append((path, token, body))
        if path.endswith("/login/jwt"):
            return json.dumps({"token": "jwt"}).encode()
        if path.endswith("/file"):
            return json.dumps([f | {"ouid": f["ouid"] + login} for f in FILES]).encode()
        return b"%PDF-" + path.encode()

    return call


def test_documents_are_filed_once_with_their_types(tmp_path):
    calls, client = [], FakePaperless()
    site = pb.Primeo("me@example.org", "pw", api(calls))
    env = {"PAPERLESS_PRIMEO_STATE_DIR": str(tmp_path)}
    assert pb.main(env, client, site, log=lambda m: None) == 0
    assert calls[0] == (
        "/api/v1/login/jwt",
        None,
        {"email": "me@example.org", "password": "pw"},
    )
    assert all(t == "jwt" for _, t, _ in calls[1:])
    assert sorted(n for n, _, _ in client.uploads) == [
        "2026-11-17 Primeo Énergie - Avoir C0001.pdf",
        "2026-11-17 Primeo Énergie - Contrat.pdf",
        "2026-11-17 Primeo Énergie - Facture F0001.pdf",
    ]
    assert pb.main(env, client, site, log=lambda m: None) == 0
    assert len(client.uploads) == 3


def test_new_ids_at_the_next_login_upload_nothing_again(tmp_path):
    client = FakePaperless()
    env = {"PAPERLESS_PRIMEO_STATE_DIR": str(tmp_path)}
    for login in ("-monday", "-tuesday"):
        calls = []
        site = pb.Primeo("me@example.org", "pw", api(calls, login))
        assert pb.main(env, client, site, log=lambda m: None) == 0
        assert len(client.uploads) == 3
        downloads = [p for p, *_ in calls if p.endswith("/content")]
        assert all(login in p for p in downloads)
        assert len(downloads) == (3 if login == "-monday" else 0)


def test_a_non_pdf_answer_is_skipped():
    site = pb.Primeo("a", "b", lambda path, token=None, body=None: b'{"token": "t"}')
    assert site.download_document(pb.Doc("F1.pdf", None, "x", "BILL", "b1")) is None
