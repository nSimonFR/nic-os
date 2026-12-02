"""pam_exec helper: admit `pocket-sudo` on a fresh Pocket ID passkey approval.

Runs as root inside sudo's PAM stack (hosts/rpi5/security/sudo-pocket-id.nix),
between the Mac signature and the Unix password. It starts an OAuth device
grant on the `sudo` client, sends the verification link to Nico's Telegram DM
(not the :8088 aggregator, which debounces), and waits for the approval. The
client demands re-authentication, so approving takes a passkey touch.

Opt-in, like mac-sudo: only a sudo started by `pocket-sudo` (POCKET_ID_SUDO=1 in
sudo's own environment, read from /proc since pam_exec clears ours) waits;
plain sudo falls through to the password at once. Any failure exits 1 and the
stack moves on; this is never the only way in.

The ID token comes straight from the token endpoint over loopback, so its
claims are checked, not its signature.
"""

import base64
import json
import os
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request

from ..httpjson import post_form
from ..logs import logger
from ..secrets import env_int, env_str, read_secret

TAG = "sudo-pocket-id"
DEVICE_GRANT = "urn:ietf:params:oauth:grant-type:device_code"
OPT_IN = b"POCKET_ID_SUDO=1"


class Config:
    def __init__(self, **kw):
        self.url = kw.get("url", "http://127.0.0.1:1411").rstrip("/")
        self.client_id = kw.get("client_id", "")
        self.secret_file = kw.get("secret_file", "")
        self.subject = kw.get("subject", "")
        self.user = kw.get("user", "")
        self.send_cmd = kw.get("send_cmd", "")
        self.timeout = kw.get("timeout", 90)

    @classmethod
    def from_env(cls, env=None):
        return cls(
            url=env_str("POCKET_ID_URL", "http://127.0.0.1:1411", env),
            client_id=env_str("CLIENT_ID", "", env),
            secret_file=env_str("CLIENT_SECRET_FILE", "", env),
            subject=env_str("EXPECTED_SUB", "", env),
            user=env_str("SUDO_USER_NAME", "", env),
            send_cmd=env_str("TELEGRAM_SEND", "", env),
            timeout=env_int("TIMEOUT", 90, env),
        )


def opted_in(ppid, proc="/proc"):
    """True when the sudo above us was started by `pocket-sudo`."""
    try:
        with open(f"{proc}/{ppid}/comm") as f:
            if f.read().strip() != "sudo":
                return False
        with open(f"{proc}/{ppid}/environ", "rb") as f:
            return OPT_IN in f.read().split(b"\0")
    except OSError:
        return False


def claims_of(id_token):
    payload = id_token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))


def check_claims(cfg, claims, started, now):
    """The reason the token is not acceptable, or None."""
    aud = claims.get("aud")
    if cfg.client_id not in ([aud] if isinstance(aud, str) else aud or []):
        return "wrong audience"
    if claims.get("sub") != cfg.subject:
        return "wrong subject"
    # Authenticated during this flow, not a session from before it.
    if (
        not isinstance(claims.get("auth_time"), (int, float))
        or claims["auth_time"] < started - 5
    ):
        return "no fresh authentication"
    if not isinstance(claims.get("exp"), (int, float)) or claims["exp"] < now:
        return "expired"
    return None


def poll(cfg, form, interval, deadline, opener, sleep, clock):
    """The token response once approved; None on denial, expiry or timeout."""
    url = f"{cfg.url}/api/oidc/token"
    while clock() < deadline:
        sleep(interval)
        try:
            return post_form(url, form, opener=opener)
        except urllib.error.HTTPError as e:
            try:
                err = json.loads(e.read().decode()).get("error")
            except ValueError:
                err = None
            if err == "slow_down":
                interval += 5
            elif err != "authorization_pending":
                return None
    return None


def main(
    env=None,
    opener=None,
    sleep=time.sleep,
    clock=time.time,
    send=None,
    log=None,
    proc="/proc",
    ppid=None,
    out=print,
):
    log = log or logger(TAG)
    env = os.environ if env is None else env
    cfg = Config.from_env(env)
    if env.get("PAM_TYPE") != "auth" or env.get("PAM_USER") != cfg.user:
        return 1
    if not opted_in(os.getppid() if ppid is None else ppid, proc):
        return 1
    if not (cfg.client_id and cfg.secret_file and cfg.subject and cfg.user):
        log(
            "FATAL: CLIENT_ID, CLIENT_SECRET_FILE, EXPECTED_SUB and SUDO_USER_NAME are required"
        )
        return 1

    send = send or (
        lambda text: subprocess.run([cfg.send_cmd, text], timeout=30, check=False)
    )
    try:
        form = {
            "client_id": cfg.client_id,
            "client_secret": read_secret(cfg.secret_file),
        }
        started = clock()
        dev = post_form(
            f"{cfg.url}/api/oidc/device/authorize",
            {**form, "scope": "openid"},
            opener=opener,
        )
        link = dev["verification_uri_complete"]
        code = dev["user_code"]
        send(
            f"🔐 <b>rpi5 sudo</b> for {cfg.user} (tty {env.get('PAM_TTY', '?')})\n"
            f"Code <code>{code}</code> — approve with your passkey:\n{link}\n"
            "Ignore it if you did not run sudo."
        )
        out(f"Approve in Pocket ID (link sent to Telegram), code {code}")
        deadline = started + min(cfg.timeout, int(dev.get("expires_in", cfg.timeout)))
        token = poll(
            cfg,
            {**form, "grant_type": DEVICE_GRANT, "device_code": dev["device_code"]},
            max(int(dev.get("interval", 5)), 1),
            deadline,
            opener,
            sleep,
            clock,
        )
        if not token or "id_token" not in token:
            log("not approved in time")
            return 1
        why = check_claims(cfg, claims_of(token["id_token"]), started, clock())
    except (
        urllib.error.URLError,
        OSError,
        ValueError,
        KeyError,
        IndexError,
        subprocess.SubprocessError,
    ) as e:
        log(f"failed: {e}")
        return 1
    if why:
        log(f"rejected: {why}")
        return 1
    log(f"approved for {cfg.user}")
    return 0
