import base64
import io
import json
import urllib.error
from types import SimpleNamespace

import pytest

from conftest import FakeResponse
from nicos_scripts.onecli import bootstrap as mod

AUTH = {"headerName": "Authorization"}
SERVICES = [
    {
        "name": "ha",
        "host": "ha.home.arpa",
        "key": "HA",
        "inject": AUTH,
        "plainHttp": True,
    },
    {
        "name": "git",
        "host": "github.com",
        "key": "GH",
        "inject": AUTH,
        "basicUser": "x",
        "git": True,
    },
    {
        "name": "trusk",
        "host": "api.linear.app",
        "key": "LIN",
        "inject": AUTH,
        "session": "linear-trusk",
        "path": "/graphql",
    },
]


class Server:
    """The slice of OneCLI's API the bootstrap uses, in memory."""

    def __init__(self):
        self.services, self.sessions, self.owner, self.n = {}, {}, None, 0

    def reply(self, method, path, body, token):
        self.n += 1
        kind, last = path.split("?")[0].split("/")[2:3], path.rsplit("/", 1)[-1]
        if path == "/auth/sign-in/email":
            return (200 if self.owner == body["password"] else 401), {}
        if path == "/auth/sign-up/email":
            self.owner = body["password"]
        elif path == "/v2/vaults":
            return 200, {"data": [], "id": "v"}
        elif path == "/v2/agent-sessions/me":
            return (200 if token in self.sessions else 401), {"id": token}
        elif path == "/v2/agent-sessions":
            self.sessions[f"t{self.n}"] = set(body["services"])
            return 201, {"token": f"t{self.n}"}
        elif kind == ["agent-sessions"]:
            self.sessions[path.split("/")[3]].add(last)
        elif kind == ["vaults"] and method == "POST":
            self.services[f"s{self.n}"] = body
            return 201, {"id": f"s{self.n}"}
        elif kind == ["vaults"]:
            return 200, {"data": [{"id": i} for i in self.services]}
        elif method == "DELETE":
            del self.services[last]
        elif method == "PATCH":
            self.services[last] |= body
        return 200, {}

    def __call__(self, req, timeout=None):
        body = json.loads(req.data) if req.data else None
        token = (req.get_header("Authorization") or "").removeprefix("Bearer ")
        path = req.full_url.removeprefix("http://oc")
        status, out = self.reply(req.get_method(), path, body, token)
        text = json.dumps(out).encode()
        if status >= 400:
            raise urllib.error.HTTPError(path, status, "", {}, io.BytesIO(text))
        return FakeResponse(text, status)


@pytest.fixture
def cfg(tmp_path):
    (tmp_path / "gateway").mkdir()
    (tmp_path / "env").write_text("BETTER_AUTH_SECRET=pw=\n")
    (tmp_path / "gateway/ca.pem").write_text("CA\n")
    (tmp_path / "base.conf").write_text("Port 1\n")
    (tmp_path / "creds").write_text("HA=real-ha\nGH=real-gh\nLIN=real-lin\n")
    return SimpleNamespace(
        addr="http://oc",
        gateway="gw:1",
        router="router:2",
        state_dir=str(tmp_path),
        router_conf=str(tmp_path / "base.conf"),
        out_dir=str(tmp_path),
        creds_file=str(tmp_path / "creds"),
        cred_files={},
        services=SERVICES,
        no_proxy=".ts.net",
        system_ca_bundle=str(tmp_path / "base.conf"),
    )


def test_fresh_install_then_rotation(cfg, tmp_path):
    server, restarts = Server(), []
    mod.run(cfg, opener=server, system=restarts.append)
    by_name = {s["name"]: s for s in server.services.values()}
    assert base64.b64decode(by_name["git"]["value"]) == b"x:real-gh"
    assert by_name["ha"]["allowPlainHttp"] and "allowPlainHttp" not in by_name["git"]
    assert by_name["trusk"]["pathPattern"] == "/graphql"
    assert "pathPattern" not in by_name["git"]
    main, trusk = server.sessions
    router = (tmp_path / "tinyproxy.conf").read_text()
    assert f'Upstream http x:{main}@gw:1 "github.com"' in router
    assert "api.linear.app" not in router
    env = (tmp_path / "proxy.env").read_text()
    assert f"LINEAR_TRUSK_PROXY=http://x:{trusk}@gw:1\n" in env
    assert "GH=__gh__\n" in env and "real-" not in env + router
    assert "github.com" in (tmp_path / "gitconfig").read_text()

    # A rotated key: new value, same tokens and files, no restart.
    (tmp_path / "creds").write_text("HA=real-2\nGH=real-gh\nLIN=real-lin\n")
    mod.run(cfg, opener=server, system=restarts.append)
    assert sorted(s["value"] for s in server.services.values())[1] == "real-2"
    assert list(server.sessions) == [main, trusk]
    assert set(server.services) <= server.sessions[main] | server.sessions[trusk]
    assert (tmp_path / "proxy.env").read_text() == env
    assert len(restarts) == 1


def test_missing_key_fails_before_any_call(cfg, tmp_path):
    (tmp_path / "creds").write_text("GH=x\n")
    server = Server()
    with pytest.raises(RuntimeError, match="no value for HA, LIN"):
        mod.run(cfg, opener=server)
    assert server.n == 0


def test_key_files_override_and_may_be_optional(cfg, tmp_path):
    (tmp_path / "creds").write_text('# x\nHA="a=b"\nRYOT=old\n')
    (tmp_path / "ryot").write_text("new\n")
    cfg.cred_files = {"RYOT": f"-{tmp_path}/ryot", "HA": f"-{tmp_path}/nope"}
    assert mod.load_creds(cfg) == {"HA": "a=b", "RYOT": "new"}
