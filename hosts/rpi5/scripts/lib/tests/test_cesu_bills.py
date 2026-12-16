"""paperless-cesu: CESU's login.urssaf.fr login in front of woob's cesu module."""

import base64
import json
import urllib.parse

import pytest

from nicos_scripts.paperless import cesu_bills


class Reply:
    def __init__(self, status=200, url="", text="", data=None, location=None):
        self.status_code = status
        self.ok = status < 400
        self.url = url
        self.text = text
        self._data = data
        self.headers = {"location": location} if location else {}
        self.is_redirect = location is not None

    def json(self):
        return self._data


class FakeSession:
    """Answers each request from a script of (method, url prefix, reply)."""

    def __init__(self, script):
        self.script = list(script)
        self.calls = []

    def _next(self, method, url, **kw):
        self.calls.append((method, url, kw))
        want_method, prefix, reply = self.script.pop(0)
        assert (method, url[: len(prefix)]) == (want_method, prefix), url
        return reply

    def get(self, url, **kw):
        return self._next("GET", url, **kw)

    def post(self, url, **kw):
        return self._next("POST", url, **kw)


def jwt(claims):
    body = base64.urlsafe_b64encode(json.dumps(claims).encode()).rstrip(b"=")
    return f"h.{body.decode()}.s"


ORIGIN = "abc%2Bdef%3D"  # stays percent-encoded: decoded, login.urssaf.fr refuses it
CALLBACK = (
    '<form id="callbackForm" action="https://login-secure.urssaf.fr/cesu/cb?x=1&amp;y=2" method="post">'
    '<input type="hidden" name="state" value="st&amp;1"></form>'
)
CODE_PAGE = (
    '<form id="form" action="https://login-secure.urssaf.fr/cesu/mfa/challenge" method="post">'
    '<input name="code"><input type="hidden" name="X-XSRF-TOKEN" value="xsrf">'
    '<input id="factorId" type="hidden" name="factorId" value="f-1"></form>'
)


def login_script(code_reply):
    back = f"{cesu_bills.CESU}/decla/index.html?page=page_se_connecter&code=auth-code&state=s"
    return [
        (
            "GET",
            f"{cesu_bills.AUTH}/authorize",
            Reply(
                url=f"https://login.urssaf.fr/providerLogin?requestOrigin={ORIGIN}&lang=fr"
            ),
        ),
        (
            "POST",
            f"{cesu_bills.AUTH}/login",
            Reply(
                202,
                data={
                    "status": 302,
                    "redirect": "https://login-secure.urssaf.fr/cesu/login/callback?a=1",
                },
            ),
        ),
        (
            "GET",
            "https://login-secure.urssaf.fr/cesu/login/callback",
            Reply(
                url="https://login-secure.urssaf.fr/cesu/login/callback", text=CALLBACK
            ),
        ),
        (
            "POST",
            "https://login-secure.urssaf.fr/cesu/cb?x=1&y=2",
            Reply(url="https://login-secure.urssaf.fr/cesu/mfa", text=CODE_PAGE),
        ),
        ("POST", "https://login-secure.urssaf.fr/cesu/mfa/challenge", code_reply),
        ("GET", "https://login-secure.urssaf.fr/cesu/next", Reply(302, location=back)),
        (
            "POST",
            f"{cesu_bills.AUTH}/token",
            Reply(
                data={
                    "access_token": "a",
                    "refresh_token": "r",
                    "id_token": jwt({"sub": "u-1"}),
                }
            ),
        ),
    ]


def test_full_login_posts_the_mailed_code_and_exchanges_it():
    hop = Reply(
        302,
        url="https://login-secure.urssaf.fr/cesu/mfa/challenge",
        location="https://login-secure.urssaf.fr/cesu/next",
    )
    session = FakeSession(login_script(hop))
    asked = []
    tokens = cesu_bills.full_login(
        session,
        "me@example.com",
        "pw",
        lambda since: asked.append(since) or "123456",
        now=lambda: 1000,
    )
    assert tokens["refresh_token"] == "r" and asked == [1000]
    authorize = urllib.parse.parse_qs(urllib.parse.urlparse(session.calls[0][1]).query)
    assert len(authorize["state"][0]) == 120
    assert authorize["code_challenge_method"] == ["S256"]
    assert session.calls[1][2]["json"]["requestOrigin"] == ORIGIN
    assert session.calls[3][2]["data"] == {"state": "st&1"}
    assert session.calls[4][2]["data"] == {
        "code": "123456",
        "X-XSRF-TOKEN": "xsrf",
        "factorId": "f-1",
    }
    exchange = session.calls[-1][2]["data"]
    assert exchange["grant_type"] == "authorization_code"
    assert exchange["code"] == "auth-code"
    assert exchange["client_id"] == cesu_bills.CLIENT_ID
    assert exchange["code_verifier"]


def test_no_mailed_code_is_a_login_error():
    session = FakeSession(login_script(None)[:4])
    with pytest.raises(cesu_bills.LoginError, match="never arrived"):
        cesu_bills.full_login(session, "u", "p", lambda since: None)


def test_a_refused_password_is_a_login_error():
    session = FakeSession(
        [
            (
                "GET",
                f"{cesu_bills.AUTH}/authorize",
                Reply(url=f"https://x/providerLogin?requestOrigin={ORIGIN}"),
            ),
            ("POST", f"{cesu_bills.AUTH}/login", Reply(401, data={})),
        ]
    )
    with pytest.raises(cesu_bills.LoginError, match="refused"):
        cesu_bills.full_login(session, "u", "p", lambda since: "1")


def test_a_working_refresh_token_is_used_and_its_successor_saved(tmp_path):
    store = cesu_bills.TokenStore(tmp_path / "tokens.json")
    store.save({"refresh_token": "old", "id_token": "i"})
    session = FakeSession(
        [
            (
                "POST",
                f"{cesu_bills.AUTH}/token",
                Reply(data={"access_token": "a2", "refresh_token": "new"}),
            )
        ]
    )
    tokens = cesu_bills.access(session, store, login=lambda s: pytest.fail("no login"))
    assert tokens["access_token"] == "a2"
    assert store.load()["refresh_token"] == "new"
    assert session.calls[0][2]["data"]["refresh_token"] == "old"
    assert (tmp_path / "tokens.json").stat().st_mode & 0o777 == 0o600


def test_a_refused_refresh_token_falls_back_to_the_full_login(tmp_path):
    store = cesu_bills.TokenStore(tmp_path / "tokens.json")
    store.save({"refresh_token": "dead"})
    session = FakeSession([("POST", f"{cesu_bills.AUTH}/token", Reply(400, data={}))])
    logs = []
    tokens = cesu_bills.access(
        session, store, login=lambda s: {"refresh_token": "fresh"}, log=logs.append
    )
    assert tokens == {"refresh_token": "fresh"} == store.load()
    assert "logging in again" in logs[0]


def test_no_token_yet_logs_in(tmp_path):
    store = cesu_bills.TokenStore(tmp_path / "tokens.json")
    tokens = cesu_bills.access(
        FakeSession([]), store, login=lambda s: {"refresh_token": "t"}
    )
    assert tokens["refresh_token"] == "t"


def test_the_backend_files_payslips_apart():
    b = cesu_bills.backend(
        {
            "CESU_DOCUMENT_TYPE": "Document administratif",
            "CESU_PAYSLIP_TYPE": "Fiche de paie",
            "CESU_SINCE": "2025-01-01",
        }
    )
    assert b.module == "cesu" and b.correspondent == "CESU"
    assert b.types == {"payslip": "Fiche de paie"}
    assert str(b.since) == "2025-01-01"
