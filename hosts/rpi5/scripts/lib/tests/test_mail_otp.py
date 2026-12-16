"""mail_otp: the code of the newest portal mail after a time, read-only."""

import email.utils

from nicos_scripts.paperless import mail_otp


def mail(sender, when, body, html=False):
    ctype = "text/html" if html else "text/plain"
    return (
        f"From: Portal <{sender}>\r\nDate: {email.utils.formatdate(when)}\r\n"
        f"Subject: Code\r\nContent-Type: {ctype}; charset=utf-8\r\n\r\n{body}\r\n"
    ).encode()


class FakeImap:
    def __init__(self, mails):
        self.mails = mails  # oldest first, like sequence numbers
        self.fetched = []
        self.readonly = None

    def select(self, box, readonly=False):
        self.readonly = readonly
        return "OK", [str(max(len(self.mails) - 3, 0)).encode()]  # stale count

    def search(self, charset, what):
        return "OK", [" ".join(str(i + 1) for i in range(len(self.mails))).encode()]

    def fetch(self, seq, what):
        self.fetched.append(what)
        return "OK", [(b"1 (BODY[] {n}", self.mails[int(seq) - 1]), b")"]

    def logout(self):
        pass


T = 1_800_000_000


def test_the_newest_portal_code_after_the_time():
    imap = FakeImap(
        [
            mail("noreply@dgfip.impots.gouv.fr", T - 600, "old code 111111"),
            mail("friend@example.com", T + 5, "call me at 222222"),
            mail(
                "noreply@dgfip.impots.gouv.fr",
                T + 10,
                "<p>Votre code : <b>345678</b></p>",
                html=True,
            ),
        ]
    )
    assert mail_otp.find_code(imap, "impots", T) == "345678"
    assert imap.readonly and all("PEEK" in w for w in imap.fetched)


def test_an_older_code_is_never_taken():
    imap = FakeImap([mail("noreply@dgfip.impots.gouv.fr", T - 5, "code 111111")])
    assert mail_otp.find_code(imap, "impots", T) is None


def test_wait_polls_until_the_mail_arrives():
    boxes = [
        FakeImap([]),
        FakeImap([mail("noreply@dgfip.impots.gouv.fr", T + 30, "code 654321")]),
    ]
    slept = []
    code = mail_otp.wait_code(
        "impots", T, lambda: boxes.pop(0), timeout=60, sleep=slept.append
    )
    assert code == "654321" and slept == [10]


def test_unknown_portal_is_a_usage_error():
    assert mail_otp.main(["bank", "0"]) == 2


def test_without_a_fresh_mail_the_last_valid_code_is_used(tmp_path, monkeypatch):
    box = FakeImap([mail("noreply@dgfip.impots.gouv.fr", T - 600, "code 777777")])
    monkeypatch.setattr(mail_otp.imaplib, "IMAP4", lambda host, port: box)
    box.login = lambda u, p: None
    (tmp_path / "pw").write_text("x")
    out = []
    monkeypatch.setattr("builtins.print", lambda *a, **k: out.append(a[0]))
    env = {"PROTON_PASS_FILE": str(tmp_path / "pw"), "MAIL_OTP_TIMEOUT": "0"}
    assert mail_otp.main(["impots", str(T)], env=env) == 0
    assert out == ["777777"]


def test_a_code_in_the_subject_is_found_in_the_portal_mailbox():
    raw = (
        f"From: CESU <noreply-cesu@secure.urssaf.fr>\r\nDate: {email.utils.formatdate(T + 10)}\r\n"
        "Subject: 482913 est votre code\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
        "Bonjour, voici votre code.\r\n"
    ).encode()
    imap = FakeImap([raw])
    boxes = []
    imap.select = lambda box, readonly=False: boxes.append(box) or ("OK", [b"1"])
    assert mail_otp.find_code(imap, "cesu", T) == "482913"
    assert boxes == ['"All Mail"']


def test_a_gmail_portal_logs_in_to_gmail(tmp_path, monkeypatch):
    seen = []

    class Gmail:
        def __init__(self, host, port):
            seen.append((host, port))

        def login(self, user, password):
            seen.append((user, password))

    monkeypatch.setattr(mail_otp.imaplib, "IMAP4_SSL", Gmail)
    (tmp_path / "pw").write_text("app-pass\n")
    env = {"GMAIL_USER": "someone@example.com", "GMAIL_PASS_FILE": str(tmp_path / "pw")}
    mail_otp.connector("idfm", env)()
    assert seen == [("imap.gmail.com", 993), ("someone@example.com", "app-pass")]
