#!/usr/bin/env python3
"""
onecli-bootstrap <config.json>: load the repo's keys into OneCLI through its API, then
write the router's tinyproxy.conf and the agents' proxy.env, ca-bundle.pem and gitconfig.

Every run replaces all keys; session tokens and the router password are kept in
state_dir/tokens.json. Config: see hosts/rpi5/security/onecli.nix.
"""

import base64
import http.cookiejar
import json
import os
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from types import SimpleNamespace

from ..logs import logger
from ..secrets import read_secret

log = logger("onecli-bootstrap")

MAIN = "agents"  # the vault, and the session behind the router
CA_VARS = (
    "SSL_CERT_FILE",
    "REQUESTS_CA_BUNDLE",
    "CURL_CA_BUNDLE",
    "NODE_EXTRA_CA_CERTS",
    "GIT_SSL_CAINFO",
    "DENO_CERT",
)


def placeholder(key):
    return f"__{key.lower()}__"


def parse_env_file(text):
    """As `. file` reads it: KEY="value" lines too."""
    out = {}
    for line in text.splitlines():
        if "=" not in line or line.lstrip().startswith("#"):
            continue
        k, v = line.split("=", 1)
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        out[k] = v
    return out


def load_creds(cfg):
    """creds_file (KEY=VAL), plus cred_files {KEY: path of a file with just the value}.

    A path starting with `-` may be missing: creds_file's value, if any, then stays.
    """
    creds = parse_env_file(Path(cfg.creds_file).read_text())
    for key, path in cfg.cred_files.items():
        if path.startswith("-") and not Path(path[1:]).exists():
            continue
        creds[key] = read_secret(path.removeprefix("-"))
    return creds


def write_owned(path, text, mode):
    """Atomic write, owned like the directory (we run as root, agents read)."""
    st = os.stat(path.parent)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text)
    os.chown(tmp, st.st_uid, st.st_gid)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


class Api:
    """OneCLI's API as the owner (cookie), or as an agent session (`token`)."""

    def __init__(self, addr, opener=None):
        self.addr = addr
        cookies = urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar())
        self.open = opener or urllib.request.build_opener(cookies).open

    def status(self, method, path, body=None, token=None):
        """(status, parsed body). Errors are statuses, not exceptions."""
        # better-auth refuses a cookie request without its own Origin.
        headers = {"Content-Type": "application/json", "Origin": self.addr}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.addr + path, data, headers, method=method)
        try:
            with self.open(req, timeout=180) as resp:  # the Pi is slow mid-deploy
                return resp.status, json.loads(resp.read() or b"null")
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode(errors="replace")

    def __call__(self, method, path, body=None):
        status, out = self.status(method, path, body)
        if status >= 300:
            raise RuntimeError(f"{method} {path}: {status} {str(out)[:200]}")
        return out


def connect(cfg, opener, sleep):
    """Sign in as the owner, creating the account on a fresh database."""
    api = Api(cfg.addr, opener)
    for _ in range(300):  # over a minute on a busy Pi, e.g. mid-deploy
        try:
            if api.status("GET", "/v1/health")[0] == 200:
                break
        except OSError:
            pass
        sleep(1)
    password = parse_env_file((Path(cfg.state_dir) / "env").read_text())
    login = {
        "email": "owner@onecli.local",
        "password": password["BETTER_AUTH_SECRET"],
    }
    if api.status("POST", "/auth/sign-in/email", login)[0] != 200:
        api("POST", "/auth/sign-up/email", {**login, "name": "owner"})
    api("GET", "/v1/auth/session")  # creates the organization on first sign-in
    return api


def load_services(api, vault, services, creds):
    """Replace every key in the vault. {session: [service id]}."""
    path = f"/v2/vaults/{vault}/services"
    for old in api("GET", f"{path}?limit=100")["data"]:
        api("DELETE", f"/v2/services/{old['id']}")
    members = {}
    for s in services:
        value = creds[s["key"]]
        if s.get("basicUser"):
            value = base64.b64encode(f"{s['basicUser']}:{value}".encode()).decode()
        body = {
            "kind": "api_key",
            "name": s["name"],
            "hostPattern": s["host"],
            "value": value,
            "injectionConfig": s["inject"],
        }
        if s.get("path"):
            body["pathPattern"] = s["path"]
        new = api("POST", path, body)["id"]
        if s.get("plainHttp"):
            api("PATCH", f"/v2/services/{new}", {"allowPlainHttp": True})
        members.setdefault(s.get("session", MAIN), []).append(new)
    return members


def session_token(api, vault, name, ids, token):
    """`token` if it still works, else a new session's; it may use services `ids`."""
    status, me = api.status("GET", "/v2/agent-sessions/me", token=token or "none")
    if status == 200:
        for i in ids:
            api("PUT", f"/v2/agent-sessions/{me['id']}/services/{i}")
        return token
    body = {"vaultId": vault, "name": name, "services": ids, "noExpiry": True}
    return api("POST", "/v2/agent-sessions", body)["token"]


def write_changed(path, text, mode):
    """True if rewritten. Hermes restarts on a new proxy.env."""
    if path.exists() and path.read_text() == text:
        return False
    write_owned(path, text, mode)
    return True


def run(cfg, opener=None, sleep=time.sleep, system=subprocess.check_call):
    creds = load_creds(cfg)
    keys = sorted({s["key"] for s in cfg.services})
    if missing := [k for k in keys if not creds.get(k)]:
        raise RuntimeError(f"no value for {', '.join(missing)}")

    api = connect(cfg, opener, sleep)
    vaults = {v["name"]: v["id"] for v in api("GET", "/v2/vaults")["data"]}
    vault = vaults.get(MAIN) or api("POST", "/v2/vaults", {"name": MAIN})["id"]
    state = Path(cfg.state_dir)
    tokens_file = state / "tokens.json"
    tokens = json.loads(tokens_file.read_text()) if tokens_file.exists() else {}
    password = tokens.setdefault("router", secrets.token_hex(24))
    for name, ids in load_services(api, vault, cfg.services, creds).items():
        tokens[name] = session_token(api, vault, name, ids, tokens.get(name))
    write_owned(tokens_file, json.dumps(tokens), 0o600)

    conf = [Path(cfg.router_conf).read_text() + f"BasicAuth agents {password}"]
    conf += [
        f'Upstream http x:{tokens[MAIN]}@{cfg.gateway} "{s["host"]}"'
        for s in cfg.services
        if "session" not in s
    ]
    if write_changed(state / "tinyproxy.conf", "\n".join(conf) + "\n", 0o400):
        system(["systemctl", "restart", "onecli-router.service"])

    out = Path(cfg.out_dir)
    bundle = out / "ca-bundle.pem"
    roots = Path(cfg.system_ca_bundle).read_text().rstrip("\n")
    ca = (state / "gateway" / "ca.pem").read_text()
    write_changed(bundle, f"{roots}\n{ca}", 0o444)
    proxy = f"http://agents:{password}@{cfg.router}"
    env = dict.fromkeys(
        ("HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy"), proxy
    )
    env |= dict.fromkeys(("NO_PROXY", "no_proxy"), cfg.no_proxy)
    env |= {"NODE_USE_ENV_PROXY": "1", **dict.fromkeys(CA_VARS, bundle)}
    env |= {k: placeholder(k) for k in keys}
    for s in cfg.services:
        if name := s.get("session"):
            var = name.upper().replace("-", "_") + "_PROXY"
            env[var] = f"http://x:{tokens[name]}@{cfg.gateway}"
    write_changed(
        out / "proxy.env", "".join(f"{k}={v}\n" for k, v in env.items()), 0o400
    )
    # Included by ~/.config/git: every git reaches these hosts through the router.
    git = "".join(
        f'[http "https://{s["host"]}/"]\n\tproxy = {proxy}\n\tsslCAInfo = {bundle}\n'
        for s in cfg.services
        if s.get("git")
    )
    write_changed(out / "gitconfig", git, 0o400)
    log(f"{len(cfg.services)} keys applied")


def main(argv=None):
    path = (argv or sys.argv[1:])[0]
    try:
        run(SimpleNamespace(**json.loads(Path(path).read_text())))
        return 0
    except (RuntimeError, OSError, ValueError, KeyError) as e:
        log(f"FATAL: {e!r}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
