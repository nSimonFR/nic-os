"""Read a login code from a mailbox, for portals that mail one.

    python -m nicos_scripts.paperless.mail_otp <portal> <epoch>

prints the code of the newest mail from <portal>'s sender received after
<epoch>, polling the local hydroxide IMAP bridge for a while. A portal may not
mail again while its last code is valid ("code renvoyé" but no mail), so with
no fresh mail it falls back to the newest code of the last MAIL_OTP_LOOKBACK
seconds (exit 1 when there is none). The mailbox is only read (BODY.PEEK): nothing is marked or moved.
Used by the patched woob franceconnect module through WOOB_OTP_CMD, and by
the CESU and Navigo fetchers through read_code(). Each portal mails one account:
Proton (hydroxide) or Gmail; the code may be in the subject.

Env: PROTON_USER, PROTON_PASS_FILE, PROTON_IMAP_PORT (as proton_poll),
GMAIL_USER, GMAIL_PASS_FILE (portals that mail Gmail),
MAIL_OTP_TIMEOUT (seconds to wait for a fresh mail, default 300),
MAIL_OTP_LOOKBACK (seconds, default 30 min: a code's lifetime).
"""

import datetime as dt
import email
import email.policy
import email.utils
import imaplib
import re
import sys
import time
from dataclasses import dataclass

from ..secrets import env_int, env_str, read_secret
from .proton_poll import DEFAULT_PASS_FILE, DEFAULT_USER, HOST, PORT

SIX_DIGITS = re.compile(r"(?<!\d)(\d{6})(?!\d)")
GMAIL_HOST = "imap.gmail.com"
DEFAULT_GMAIL_PASS_FILE = "/run/agenix/gmail-app-password"


@dataclass(frozen=True)
class Portal:
    domain: str  # sender domain
    pattern: re.Pattern = SIX_DIGITS
    account: str = "proton"  # or "gmail"
    mailbox: str = "INBOX"


PORTALS = {
    "impots": Portal("impots.gouv.fr"),
    "ameli": Portal("assurance-maladie.fr"),
    # A Proton rule archives these: they are only in All Mail.
    "cesu": Portal("secure.urssaf.fr", mailbox='"All Mail"'),
    "idfm": Portal("iledefrance-mobilites.fr", account="gmail"),
    "generali": Portal("generali.fr", mailbox='"All Mail"'),
}
LAST = 20  # newest messages looked at per poll


def received(msg):
    try:
        when = email.utils.parsedate_to_datetime(msg["Date"])
    except (TypeError, ValueError):
        return 0
    if when.tzinfo is None:  # "-0000": UTC, not local time
        when = when.replace(tzinfo=dt.timezone.utc)
    return when.timestamp()


def text_of(msg):
    parts = [
        p for p in msg.walk() if p.get_content_type() in ("text/plain", "text/html")
    ]
    out = []
    for p in parts:
        body = (
            p.get_content() if hasattr(p, "get_content") else p.get_payload(decode=True)
        )
        if isinstance(body, bytes):
            body = body.decode(p.get_content_charset() or "utf-8", "replace")
        out.append(re.sub(r"<[^>]+>", " ", body))
    return "\n".join(out)


def find_code(imap, portal, since):
    """The code in the newest matching mail after `since`, or None."""
    p = PORTALS[portal]
    imap.select(p.mailbox, readonly=True)
    # hydroxide's SELECT count lags behind new mail for minutes; SEARCH does not.
    typ, data = imap.search(None, "ALL")
    for seq in reversed(data[0].split()[-LAST:]):
        typ, parts = imap.fetch(seq.decode(), "(BODY.PEEK[])")
        raw = next((p[1] for p in parts if isinstance(p, tuple)), None)
        if not raw:
            continue
        msg = email.message_from_bytes(raw, policy=email.policy.default)
        if received(msg) < since:
            break  # newest first: the rest is older
        sender = email.utils.parseaddr(str(msg["From"] or ""))[1].lower()
        if not sender.endswith(p.domain):
            continue
        m = p.pattern.search(f"{msg['Subject'] or ''}\n{text_of(msg)}")
        if m:
            return m.group(1)
    return None


def wait_code(portal, since, connect, timeout=300, every=10, sleep=time.sleep):
    deadline = time.monotonic() + timeout
    while True:
        imap = connect()
        try:
            code = find_code(imap, portal, since)
        finally:
            imap.logout()
        if code or time.monotonic() >= deadline:
            return code
        sleep(every)


def connector(portal, env=None):
    """A function opening a logged-in IMAP session on the portal's account."""
    if PORTALS[portal].account == "gmail":
        user = env_str("GMAIL_USER", "", env)
        password = read_secret(env_str("GMAIL_PASS_FILE", DEFAULT_GMAIL_PASS_FILE, env))
        host, port, cls = GMAIL_HOST, 993, imaplib.IMAP4_SSL
    else:
        user = env_str("PROTON_USER", DEFAULT_USER, env)
        password = read_secret(env_str("PROTON_PASS_FILE", DEFAULT_PASS_FILE, env))
        host, port, cls = HOST, env_int("PROTON_IMAP_PORT", PORT, env), imaplib.IMAP4

    def connect():
        imap = cls(host, port)
        imap.login(user, password)
        return imap

    return connect


def read_code(portal, since, env=None, connect=None):
    """The code mailed after `since` (epoch), or the last still-valid one; None
    when there is neither."""
    connect = connect or connector(portal, env)
    code = wait_code(portal, since, connect, env_int("MAIL_OTP_TIMEOUT", 300, env))
    if not code:
        lookback = env_int("MAIL_OTP_LOOKBACK", 30 * 60, env)
        code = wait_code(portal, since - lookback, connect, timeout=0)
    return code


def main(argv=None, env=None):
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 2 or argv[0] not in PORTALS:
        print(f"usage: mail_otp {{{','.join(PORTALS)}}} <epoch>", file=sys.stderr)
        return 2
    code = read_code(argv[0], int(argv[1]), env)
    if not code:
        print(f"no {argv[0]} code mailed after {argv[1]}", file=sys.stderr)
        return 1
    print(code)
    return 0


if __name__ == "__main__":
    sys.exit(main())
