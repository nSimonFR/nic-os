"""paperless-sogessur: SG's insurance e-documents, listed and downloaded."""

import datetime as dt

from nicos_scripts.paperless import sogessur_bills as sb

JAN_3 = "1767394800000"  # 2026-01-03 00:00 Paris
FEB_5 = "1738710000000"  # 2025-02-05 00:00 Paris

ABOS = {
    "donnees": {
        "listAbonnementEDocumentDto": [
            {
                "prestationIdTechnique": "bank",
                "infosProduitPrestation": {"produit": "COMPTE_COURANT"},
            },
            {
                "prestationIdTechnique": "ins",
                "infosProduitPrestation": {"produit": "ASSURANCE_DOMMAGE"},
            },
        ]
    }
}
RELEVES = {
    "commun": {"statut": "OK"},
    "donnees": {
        "edocumentDto": {
            "assuDommageDocumentsResult": {
                "listDocsAssuDommage": [
                    {
                        "prestationLabel": "Documents généraux",
                        "documents": {
                            JAN_3: [
                                {
                                    "referenceTechniqueEncode": "r1",
                                    "labelReleve": "Avis d'échéance",
                                    "codeDocument": "AE",
                                }
                            ]
                        },
                    },
                    {
                        "prestationLabel": "Habitation - Résidence principale 75000 PARIS N°....1",
                        "documents": {
                            FEB_5: [
                                {
                                    "referenceTechniqueEncode": "r2",
                                    "labelReleve": "Lettre de bienvenue",
                                    "codeDocument": "LBMR",
                                }
                            ]
                        },
                    },
                ]
            }
        }
    },
}


class Reply:
    def __init__(self, data=None, content=b""):
        self.data, self.content = data, content

    def json(self):
        return self.data

    def raise_for_status(self):
        pass


class Session:
    def __init__(self):
        self.calls = []

    def get(self, url, params=None, headers=None, timeout=None):
        self.calls.append((url, params or {}))
        if url.endswith("engagements-courriers-authsec.json"):
            return Reply(ABOS)
        if url.endswith("releves-authsec.json"):
            return Reply(RELEVES)
        if url.endswith(".pdf"):
            return Reply(content=b"%PDF-1.4")
        return Reply()


def test_letters_of_the_insurance_subscription_are_listed_with_their_contract():
    session = Session()
    site = sb.Sogessur(session, lambda p: "https://sg" + p, today=dt.date(2026, 12, 18))
    (sub,) = site.iter_subscription()
    assert sub.tech == "ins"
    docs = list(site.iter_documents(sub))
    assert [(d.id, d.date, d.label, d.type) for d in docs] == [
        ("r1", dt.date(2026, 1, 3), "Avis d'échéance", ""),
        ("r2", dt.date(2025, 2, 5), "Habitation - Lettre de bienvenue", "contract"),
    ]
    url, params = session.calls[-1]
    assert params["b64e200_prestationIdTechnique"] == "ins"
    assert params["dt10_dateDebut"] == "18/12/2020"
    assert site.download_document(docs[0]) == b"%PDF-1.4"
    url, params = session.calls[-1]
    assert url == "https://sg" + sb.PDF and params["b64e200_refTechnique"] == "r1"


def test_html_instead_of_a_pdf_is_no_file():
    session = Session()
    session.get = lambda *a, **k: Reply(content=b"<html>")
    site = sb.Sogessur(session, lambda p: p, today=dt.date(2026, 12, 18))
    doc = sb.Doc("r", dt.date(2026, 1, 1), "x", "r")
    doc.tech = "ins"
    assert site.download_document(doc) is None
