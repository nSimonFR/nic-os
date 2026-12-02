"""sudo-pocket-id: only a fresh, matching passkey approval admits sudo."""

import base64
import io
import json
import urllib.error

from conftest import FakeOpener, json_reply

from nicos_scripts.security import sudo_pocket_id as spi

SUB = "1f9b7463-4960-427b-b49d-9c5c8b2df3ca"
NOW = 1_000_000.0
DEVICE = {
    "device_code": "dev",
    "user_code": "ABCD-1234",
    "verification_uri_complete": "https://pid/device?code=ABCD-1234",
    "expires_in": 600,
    "interval": 5,
}


def jwt(**claims):
    base = {"aud": "sudo", "sub": SUB, "auth_time": NOW + 3, "exp": NOW + 600}
    body = json.dumps({**base, **claims}).encode()
    return "h." + base64.urlsafe_b64encode(body).decode().rstrip("=") + ".s"


def token(**claims):
    return json_reply({"id_token": jwt(**claims)})


def pending(error="authorization_pending"):
    def reply():
        raise urllib.error.HTTPError(
            "u",
            400,
            "Bad Request",
            {},
            io.BytesIO(json.dumps({"error": error}).encode()),
        )

    return reply


class Run:
    def __init__(
        self, tmp_path, replies, comm="sudo", environ=b"A=1\0POCKET_ID_SUDO=1\0", **env
    ):
        (tmp_path / "secret").write_text("s3cret\n")
        proc = tmp_path / "proc" / "42"
        proc.mkdir(parents=True, exist_ok=True)
        (proc / "comm").write_text(comm + "\n")
        (proc / "environ").write_bytes(environ)
        self.env = {
            "PAM_TYPE": "auth",
            "PAM_USER": "nsimon",
            "PAM_TTY": "pts/3",
            "CLIENT_ID": "sudo",
            "CLIENT_SECRET_FILE": str(tmp_path / "secret"),
            "EXPECTED_SUB": SUB,
            "SUDO_USER_NAME": "nsimon",
            "TIMEOUT": "90",
            **env,
        }
        self.op = FakeOpener([json_reply(DEVICE), *replies])
        self.sent, self.said, self.logs, self.slept = [], [], [], []
        self.clock = iter(range(1_000_000, 1_001_000, 1))
        self.tmp = tmp_path

    def go(self):
        return spi.main(
            env=self.env,
            opener=self.op,
            sleep=self.slept.append,
            clock=lambda: float(next(self.clock)),
            send=self.sent.append,
            log=self.logs.append,
            proc=str(self.tmp / "proc"),
            ppid=42,
            out=self.said.append,
        )


def test_approval_admits_and_link_goes_to_telegram(tmp_path):
    r = Run(tmp_path, [pending(), token()])
    assert r.go() == 0
    assert len(r.sent) == 1 and "https://pid/device?code=ABCD-1234" in r.sent[0]
    assert "https://" not in r.said[0] and "ABCD-1234" in r.said[0]
    assert r.slept == [5, 5]
    form = r.op.requests[0].data.decode()
    assert "client_secret=s3cret" in form and "scope=openid" in form
    assert "device_code=dev" in r.op.requests[2].data.decode()


def test_plain_sudo_falls_through_without_any_request(tmp_path):
    r = Run(tmp_path, [token()], environ=b"A=1\0")
    assert r.go() == 1 and r.op.requests == [] and r.sent == []


def test_a_parent_that_is_not_sudo_does_not_count(tmp_path):
    r = Run(tmp_path, [token()], comm="bash")
    assert r.go() == 1 and r.op.requests == []


def test_other_user_or_phase_is_ignored(tmp_path):
    assert Run(tmp_path, [token()], PAM_USER="root").go() == 1
    assert Run(tmp_path, [token()], PAM_TYPE="account").go() == 1


def test_denial_stops_polling(tmp_path):
    r = Run(tmp_path, [pending("access_denied")])
    assert r.go() == 1 and len(r.op.requests) == 2


def test_no_approval_times_out(tmp_path):
    r = Run(tmp_path, [pending()], TIMEOUT="12")
    assert r.go() == 1 and "not approved" in r.logs[-1]


def test_slow_down_widens_the_interval(tmp_path):
    r = Run(tmp_path, [pending("slow_down"), token()])
    assert r.go() == 0 and r.slept == [5, 10]


def test_wrong_subject_is_rejected(tmp_path):
    r = Run(tmp_path, [token(sub="someone-else")])
    assert r.go() == 1 and "subject" in r.logs[-1]


def test_wrong_audience_is_rejected(tmp_path):
    assert Run(tmp_path, [token(aud=["immich"])]).go() == 1
    assert Run(tmp_path, [token(aud=["x", "sudo"])]).go() == 0


def test_login_from_before_the_flow_is_rejected(tmp_path):
    r = Run(tmp_path, [token(auth_time=NOW - 3600)])
    assert r.go() == 1 and "fresh" in r.logs[-1]
    assert Run(tmp_path, [token(auth_time=None)]).go() == 1


def test_expired_token_is_rejected(tmp_path):
    assert Run(tmp_path, [token(exp=NOW - 1)]).go() == 1


def test_unreachable_pocket_id_fails_closed(tmp_path):
    def down():
        raise urllib.error.URLError("refused")

    r = Run(tmp_path, [])
    r.op = FakeOpener([down])
    assert r.go() == 1 and r.sent == []


def test_missing_config_fails_closed(tmp_path):
    assert Run(tmp_path, [token()], EXPECTED_SUB="").go() == 1
