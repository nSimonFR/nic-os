"""paperless-kereis: Kereis letters over its JSON API, with the TOTP step."""

import json

from test_paperless import FakePaperless

from nicos_scripts.paperless import kereis_bills as kb

CONTRACTS = [
    {
        "id": 7,
        "courriers": [
            {
                "id": 1,
                "dateEmission": "2026-02-11",
                "libelle": "Information droit résiliation",
                "sensible": False,
            },
        ],
        "documents": [
            {
                "id": 2,
                "dateEmission": "2025-01-06",
                "libelle": "NOTICE D'ASSURANCE",
                "sensible": False,
            },
            {
                "id": 3,
                "dateEmission": "2025-01-06",
                "libelle": "QUESTIONNAIRE DE SANTE",
                "sensible": True,
            },
        ],
    }
]


class FakeApi:
    def __init__(self):
        self.calls, self.xsrf = [], None

    def __call__(self, method, path, body=None):
        self.calls.append((method, path, body, self.xsrf))
        if path == "/open/login-email":
            return json.dumps(
                {
                    "xsrf-token": "x",
                    "mfa": {"actif": True},
                    "mfaValideAutomatiquement": False,
                }
            ).encode()
        if path == "/secure/challenge/authenticator":
            return b"{}"
        if path == "/secure/contrats/details":
            return json.dumps(CONTRACTS).encode()
        return b"%PDF-" + path.encode()


def test_totp_matches_rfc_6238():
    # RFC 6238 test key "12345678901234567890", T = 59 s -> 94287082 (8 digits)
    secret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
    assert kb.totp(secret, now=59) == "287082"


def test_letters_are_filed_once_and_sensitive_pieces_skipped(tmp_path):
    api, client = FakeApi(), FakePaperless()
    site = kb.Kereis("me@example.org", "pw", "GEZDGNBVGY3TQOJQ", api)
    env = {"PAPERLESS_KEREIS_STATE_DIR": str(tmp_path)}
    assert kb.main(env, client, site, log=lambda m: None) == 0
    assert api.calls[1][1] == "/secure/challenge/authenticator"
    assert api.calls[1][3] == "x" and len(api.calls[1][2]["code"]) == 6
    assert sorted(n for n, _, _ in client.uploads) == [
        "2025-01-06 Kereis Cardif - Notice d'assurance.pdf",
        "2026-02-11 Kereis Cardif - Information droit résiliation.pdf",
    ]
    assert kb.main(env, client, site, log=lambda m: None) == 0
    assert len(client.uploads) == 2
