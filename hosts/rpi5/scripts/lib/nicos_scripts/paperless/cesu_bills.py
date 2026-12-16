"""paperless-cesu: CESU payslips, direct-debit notices and tax certificates.

woob's cesu module reads every document but can no longer log in: CESU moved
its login to login.urssaf.fr (OIDC with PKCE and a code mailed at each login),
woob's `direct` login gets a 401, and its FranceConnect login fails on CESU's
side (error Y04C013C). So the module's do_login is replaced:

1. A refresh token from the state dir gets a fresh access token (it rotates:
   the new one is saved at once). It dies within hours unused, so in practice
   only a same-night retry uses it.
2. With no token, or a refused one, the full login runs: vault login, the
   code CESU mails (read from Proton by mail_otp), then the code exchange.
3. `authenticationPanorama` turns the access token into a CESU session, and
   the module's own pages and downloads work as they are.

The documents go through woob_bills.run(): dedup (sent.json), the no-ai tag
and the exit code work as for woob.

Env: CESU_VAULT_ITEM, CESU_CORRESPONDENT, CESU_DOCUMENT_TYPE (notices and
certificates), CESU_PAYSLIP_TYPE, CESU_SINCE
(YYYY-MM-DD), PAPERLESS_WOOB_MODULES, PAPERLESS_CESU_STATE_DIR,
PAPERLESS_CESU_DRY=1, mail_otp's Proton variables, plus woob_bills' Paperless
and vault variables.
"""

import base64
import datetime as dt
import hashlib
import html
import json
import os
import re
import secrets
import string
import sys
import time
import urllib.parse
from pathlib import Path

from . import mail_otp
from . import woob_bills as wb

AUTH = "https://login.urssaf.fr/api/oauth/v1"
CESU = "https://www.cesu.urssaf.fr"
# CESU's own web client (public: it is in the site's JavaScript).
CLIENT_ID = "841c2297-fdf5-423b-9e49-948289837936"
REDIRECT_URI = f"{CESU}/decla/index.html?page=page_se_connecter"
SCOPE = "openid offline_access panorama.idp"
UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/146.0 Safari/537.36"


class LoginError(Exception):
    pass


def claims(jwt):
    part = jwt.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))


def random_text(n):
    """The authorize endpoint wants a 120-character state and a long nonce."""
    alphabet = string.ascii_letters + string.digits
    return "".join(secrets.choice(alphabet) for _ in range(n))


def pkce():
    verifier = secrets.token_urlsafe(48)
    digest = hashlib.sha256(verifier.encode()).digest()
    return verifier, base64.urlsafe_b64encode(digest).rstrip(b"=").decode()


def form_action(page, form_id):
    m = re.search(rf'<form[^>]*id="{form_id}"[^>]*action="([^"]+)"', page)
    if not m:
        raise LoginError(f"no {form_id} form on the login page")
    return html.unescape(m.group(1))


def form_inputs(page, form_id):
    """The named inputs of a form, as posted by the browser."""
    m = re.search(rf'<form[^>]*id="{form_id}".*?</form>', page, re.S)
    out = {}
    for tag in re.findall(r"<input[^>]*>", m.group(0) if m else ""):
        name = re.search(r'name="([^"]*)"', tag)
        value = re.search(r'value="([^"]*)"', tag)
        if name:
            out[html.unescape(name.group(1))] = html.unescape(
                value.group(1) if value else ""
            )
    return out


def hidden(page, name):
    m = re.search(rf'name="{re.escape(name)}"[^>]*value="([^"]*)"', page)
    if not m:
        raise LoginError(f"no {name} on the code page")
    return html.unescape(m.group(1))


def full_login(session, user, password, read_code, now=time.time):
    """Vault login + mailed code -> the token response (with refresh_token)."""
    verifier, challenge = pkce()
    query = urllib.parse.urlencode(
        {
            "client_id": CLIENT_ID,
            "redirect_uri": REDIRECT_URI,
            "response_type": "code",
            "scope": SCOPE,
            "state": random_text(120),
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "nonce": random_text(53),
        },
        quote_via=urllib.parse.quote,
    )
    r = session.get(f"{AUTH}/authorize?{query}")
    if "requestOrigin=" not in r.url:
        raise LoginError(f"authorize did not reach the login page ({r.status_code})")
    # Sent back as it is in the URL (still percent-encoded): decoded, it is refused.
    origin = re.search(r"[?&]requestOrigin=([^&#]*)", r.url).group(1)
    sent = int(now())
    r = session.post(
        f"{AUTH}/login",
        json={
            "username": user,
            "password": password,
            "requestOrigin": origin,
            "g-recaptcha-response": None,
        },
        headers={"Origin": "https://login.urssaf.fr", "Referer": r.url},
    )
    redirect = r.json().get("redirect") if r.ok else None
    if not redirect:
        raise LoginError(f"login refused ({r.status_code})")
    r = session.get(urllib.parse.urljoin("https://login.urssaf.fr", redirect))
    r = session.post(
        form_action(r.text, "callbackForm"),
        data=form_inputs(r.text, "callbackForm"),
        headers={"Referer": r.url},
    )
    page, url = r.text, r.url
    form_action(page, "form")  # the code page, before waiting for its mail
    code = read_code(sent)
    if not code:
        raise LoginError("CESU's login code never arrived")
    r = session.post(
        form_action(page, "form"),
        data={
            "code": code,
            "X-XSRF-TOKEN": hidden(page, "X-XSRF-TOKEN"),
            "factorId": hidden(page, "factorId"),
        },
        headers={"Referer": url},
        allow_redirects=False,
    )
    for _ in range(10):
        location = r.headers.get("location", "")
        if not r.is_redirect:
            break
        if location.startswith(f"{CESU}/decla/index.html"):
            params = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)
            return token(
                session,
                {
                    "grant_type": "authorization_code",
                    "code": params["code"][0],
                    "redirect_uri": REDIRECT_URI,
                    "code_verifier": verifier,
                },
            )
        r = session.get(urllib.parse.urljoin(r.url, location), allow_redirects=False)
    raise LoginError(f"the code was not accepted ({r.status_code})")


def token(session, data):
    r = session.post(f"{AUTH}/token", data={"client_id": CLIENT_ID, **data})
    if not r.ok:
        raise LoginError(f"token endpoint refused ({r.status_code})")
    return r.json()


class TokenStore:
    """The token response in the state dir (0600: it is a login)."""

    def __init__(self, path):
        self.path = Path(path)

    def load(self):
        try:
            return json.loads(self.path.read_text())
        except FileNotFoundError:
            return {}

    def save(self, tokens):
        tmp = self.path.with_suffix(".tmp")
        tmp.touch(mode=0o600)
        tmp.write_text(json.dumps(tokens))
        os.replace(tmp, self.path)


def access(session, store, login, log=print):
    """Fresh tokens: by refresh token when it still works, else full login."""
    tokens = store.load()
    if tokens.get("refresh_token"):
        try:
            tokens = {
                **tokens,
                **token(
                    session,
                    {
                        "grant_type": "refresh_token",
                        "refresh_token": tokens["refresh_token"],
                    },
                ),
            }
            store.save(tokens)
            return tokens
        except LoginError as exc:
            log(f"cesu: refresh token refused ({exc}), logging in again")
    tokens = login(session)
    store.save(tokens)
    return tokens


def panorama_login(browser, tokens):
    """The woob browser's session from an access token."""
    browser.session.cookies.clear()
    browser.location(
        f"{CESU}/cesuwebdec/authenticationPanorama",
        json={
            "username": claims(tokens["id_token"])["sub"],
            "token": tokens["access_token"],
        },
        headers={"X-Requested-With": "XMLHttpRequest"},
    )
    browser.status.go()
    browser.employer = browser.page.get_object().get("numero")
    if not browser.employer:
        raise LoginError("CESU session has no employer number")


def backend(env):
    since = env.get("CESU_SINCE")
    payslip = env.get("CESU_PAYSLIP_TYPE", "")
    return wb.Backend(
        name="cesu",
        module="cesu",
        # Placeholders: do_login is replaced, but the module wants a login.
        params={"login_source": "direct", "username": "-", "password": "-"},
        correspondent=env.get("CESU_CORRESPONDENT", "CESU"),
        document_type=env.get("CESU_DOCUMENT_TYPE", ""),
        since=dt.date.fromisoformat(since) if since else None,
        types={"payslip": payslip} if payslip else {},
    )


def vault_login(env, opener=None):
    from ..vaultwarden.agents import open_agent

    user, password = open_agent(env, opener).credentials(env["CESU_VAULT_ITEM"])
    if not (user and password):
        raise ValueError("CESU vault item has no username or password")
    return user, password


def main(env=None, client=None):
    import requests

    env = os.environ if env is None else env
    state_dir = Path(env.get("PAPERLESS_CESU_STATE_DIR", "/var/lib/paperless-cesu"))
    if client is None:
        with open(env["PAPERLESS_PASSWORD_FILE"]) as f:
            client = wb.Paperless(
                env.get("PAPERLESS_URL", "http://127.0.0.1:8220"),
                env.get("PAPERLESS_USER", "nsimon"),
                f.read().strip(),
            )
    store = TokenStore(state_dir / "tokens.json")

    def login(session):
        user, password = vault_login(env)
        return full_login(
            session,
            user,
            password,
            lambda since: mail_otp.read_code("cesu", since, env),
        )

    build, close = wb.woob_builder(env["PAPERLESS_WOOB_MODULES"], str(state_dir))

    def build_cesu(b):
        module = build(b)
        session = requests.Session()
        session.headers["User-Agent"] = UA
        browser = module.browser
        type(browser).do_login = lambda self: panorama_login(
            self, access(session, store, login)
        )
        return module

    try:
        return wb.run(
            [backend(env)],
            client,
            build_cesu,
            str(state_dir / "sent.json"),
            dry=env.get("PAPERLESS_CESU_DRY") == "1",
        )
    finally:
        close()


if __name__ == "__main__":
    sys.exit(main())
