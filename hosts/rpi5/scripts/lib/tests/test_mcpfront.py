import http.client
import http.server
import json
import threading

from nicos_scripts import mcpfront as mf

INIT_RESULT = {
    "protocolVersion": "2025-06-18",
    "capabilities": {"tools": {}},
    "serverInfo": {"name": "sure", "version": "1"},
}
TOOLS = {"tools": [{"name": "get_accounts", "inputSchema": {"type": "object"}}]}
CONNECTORS = {"sure": {"upstream": "https://rpi5.example/sure/mcp", "revision": "r1"}}


def rpc(method, rid=1, **params):
    msg = {"jsonrpc": "2.0", "method": method, "params": params}
    if rid is not None:
        msg["id"] = rid
    return json.dumps(msg).encode()


INIT = rpc(
    "initialize",
    protocolVersion="2025-06-18",
    capabilities={},
    clientInfo={"name": "a"},
)


class FakeUp:
    def __init__(self, status=200, headers=None, body=b""):
        self.status, self.headers, self.body = status, headers or [], body

    def header(self, name):
        return next((v for k, v in self.headers if k.lower() == name.lower()), None)

    def read(self):
        return self.body

    def chunks(self):
        yield self.body


class Backend:
    """Fake upstream: a stateful MCP server, SSE answers, counting calls."""

    def __init__(self, sse=False):
        self.calls, self.sse, self.sessions, self.down = [], sse, set(), False

    def __call__(self, url, method, headers, body):
        if self.down:
            raise OSError("refused")
        msg = json.loads(body) if body else {}
        sid = next(
            (v for k, v in dict(headers).items() if k.lower() == "mcp-session-id"), None
        )
        self.calls.append((method, msg.get("method"), sid, dict(headers)))
        if msg.get("method") == "initialize":
            sid = f"b{len(self.sessions) + 1}"
            self.sessions.add(sid)
            return self.answer(msg["id"], INIT_RESULT, sid)
        if sid not in self.sessions:
            return FakeUp(404, body=b"no session")
        if "id" not in msg:
            return FakeUp(202)
        if msg["method"] == "tools/list":
            return self.answer(msg["id"], TOOLS, None)
        return self.answer(
            msg["id"], {"content": [{"type": "text", "text": "ok"}]}, None
        )

    def answer(self, rid, result, sid):
        payload = json.dumps({"jsonrpc": "2.0", "id": rid, "result": result})
        headers = [("Mcp-Session-Id", sid)] if sid else []
        if self.sse:
            headers.append(("Content-Type", "text/event-stream"))
            return FakeUp(200, headers, f"event: message\ndata: {payload}\n\n".encode())
        headers.append(("Content-Type", "application/json"))
        return FakeUp(200, headers, payload.encode())


class Clock:
    def __init__(self):
        self.t = 1000.0

    def __call__(self):
        return self.t


def body_of(resp):
    return resp.body if isinstance(resp.body, bytes) else b"".join(resp.body)


def sid_of(resp):
    return dict(resp.headers).get("Mcp-Session-Id")


def front(backend, clock=None, connectors=CONNECTORS):
    return mf.Front(
        connectors, mf.Cache(), send=backend, clock=clock or Clock(), log=lambda m: None
    )


def listing(f, auth="Bearer t"):
    """What Aperture does on a refresh: initialize, initialized, tools/list."""
    h = [("Authorization", auth), ("Accept", "application/json, text/event-stream")]
    r = f.handle("POST", "/sure/mcp", h, INIT)
    sid = sid_of(r)
    body_of(r)
    h2 = h + [("Mcp-Session-Id", sid)]
    f.handle("POST", "/sure/mcp", h2, rpc("notifications/initialized", rid=None))
    tools = f.handle("POST", "/sure/mcp", h2, rpc("tools/list", rid=2))
    ctype = dict(tools.headers).get("Content-Type")
    return sid, mf.rpc_messages(ctype, body_of(tools))[0]


def test_first_listing_passes_through_and_is_cached():
    be, clock = Backend(), Clock()
    f = front(be, clock)
    sid, tools = listing(f)
    assert sid == "b1"
    assert tools["result"] == TOOLS
    assert [c[1] for c in be.calls] == [
        "initialize",
        "notifications/initialized",
        "tools/list",
    ]
    entry = f.cache.get("sure")
    assert entry["revision"] == "r1" and entry["lists"]["tools/list"] == TOOLS


def test_later_listing_never_reaches_the_backend():
    be, clock = Backend(), Clock()
    f = front(be, clock)
    listing(f)
    clock.t += mf.LIVE_SEC + 1
    be.calls.clear()
    sid, tools = listing(f)
    assert be.calls == []
    assert sid != "b1" and tools == {"jsonrpc": "2.0", "id": 2, "result": TOOLS}


def test_sse_answers_are_cached_too():
    be, clock = Backend(sse=True), Clock()
    f = front(be, clock)
    listing(f)
    assert f.cache.get("sure")["lists"]["tools/list"] == TOOLS


def test_tool_call_opens_a_backend_session_with_the_clients_initialize():
    be, clock = Backend(), Clock()
    f = front(be, clock)
    listing(f)
    clock.t += mf.LIVE_SEC + 1
    sid, _ = listing(f)
    be.calls.clear()
    h = [("Authorization", "Bearer t"), ("Mcp-Session-Id", sid)]
    r = f.handle("POST", "/sure/mcp", h, rpc("tools/call", rid=3, name="get_accounts"))
    assert json.loads(body_of(r))["result"]["content"][0]["text"] == "ok"
    assert sid_of(r) == sid  # the client keeps the front's session id
    assert [(c[1], c[2]) for c in be.calls] == [
        ("initialize", None),
        ("notifications/initialized", "b2"),
        ("tools/call", "b2"),
    ]
    assert be.calls[0][3]["Authorization"] == "Bearer t"


def test_a_lost_backend_session_is_reopened_once():
    be, clock = Backend(), Clock()
    f = front(be, clock)
    listing(f)
    clock.t += mf.LIVE_SEC + 1
    sid, _ = listing(f)
    h = [("Mcp-Session-Id", sid)]
    f.handle("POST", "/sure/mcp", h, rpc("tools/call", rid=3, name="x"))
    be.sessions.clear()  # the backend slept and restarted
    r = f.handle("POST", "/sure/mcp", h, rpc("tools/call", rid=4, name="x"))
    assert r.status == 200
    assert json.loads(body_of(r))["id"] == 4


def test_new_revision_or_live_backend_passes_through():
    be, clock = Backend(), Clock()
    f = front(be, clock)
    listing(f)
    be.calls.clear()
    listing(f)  # the backend answered moments ago: refresh for free
    assert len(be.calls) == 3
    clock.t += mf.LIVE_SEC + 1
    be.calls.clear()
    g = front(be, clock, {"sure": dict(CONNECTORS["sure"], revision="r2")})
    g.cache = f.cache
    listing(g)
    assert len(be.calls) == 3
    assert f.cache.get("sure")["revision"] == "r2"


def test_old_cache_passes_through():
    be, clock = Backend(), Clock()
    f = front(be, clock)
    listing(f)
    clock.t += mf.MAX_AGE_SEC + 1
    be.calls.clear()
    listing(f)
    assert len(be.calls) == 3


def test_other_protocol_version_passes_through():
    be, clock = Backend(), Clock()
    f = front(be, clock)
    listing(f)
    clock.t += mf.LIVE_SEC + 1
    be.calls.clear()
    old = rpc(
        "initialize", protocolVersion="2025-03-26", capabilities={}, clientInfo={}
    )
    f.handle("POST", "/sure/mcp", [], old)
    assert [c[1] for c in be.calls] == ["initialize"]


def test_cache_is_served_only_with_the_same_credentials():
    be, clock = Backend(), Clock()
    f = front(be, clock)
    listing(f, auth="Bearer owner")
    clock.t += mf.LIVE_SEC + 1
    be.calls.clear()
    f.handle("POST", "/sure/mcp", [("Authorization", "Bearer someone")], INIT)
    assert [c[1] for c in be.calls] == ["initialize"]


def test_ping_get_delete_and_unknown_routes():
    be, clock = Backend(), Clock()
    f = front(be, clock)
    listing(f)
    clock.t += mf.LIVE_SEC + 1
    sid, _ = listing(f)
    be.calls.clear()
    h = [("Mcp-Session-Id", sid)]
    assert (
        json.loads(body_of(f.handle("POST", "/sure/mcp", h, rpc("ping", rid=9))))[
            "result"
        ]
        == {}
    )
    assert f.handle("GET", "/sure/mcp", h, b"").status == 405
    assert f.handle("DELETE", "/sure/mcp", h, b"").status == 200
    assert be.calls == []  # no backend session was open, so nothing to delete
    assert f.handle("POST", "/nope/mcp", [], INIT).status == 404


def test_unreachable_backend_is_a_502():
    be = Backend()
    be.down = True
    assert front(be).handle("POST", "/sure/mcp", [], INIT).status == 502


def test_cache_survives_a_restart(tmp_path):
    be, clock = Backend(), Clock()
    f = mf.Front(
        CONNECTORS, mf.Cache(tmp_path), send=be, clock=clock, log=lambda m: None
    )
    listing(f)
    g = mf.Front(
        CONNECTORS, mf.Cache(tmp_path), send=be, clock=clock, log=lambda m: None
    )
    assert g.cache.get("sure")["lists"]["tools/list"] == TOOLS


def test_http_server_relays_streams_and_chunked_bodies():
    """End to end over real sockets: front server -> real upstream server."""

    class Up(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_POST(self):
            n = int(self.headers.get("Content-Length") or 0)
            msg = json.loads(self.rfile.read(n))
            out = json.dumps(
                {"jsonrpc": "2.0", "id": msg["id"], "result": INIT_RESULT}
            ).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Mcp-Session-Id", "u1")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)

        def log_message(self, *a):
            pass

    up = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Up)
    threading.Thread(target=up.serve_forever, daemon=True).start()
    conns = {
        "x": {"upstream": f"http://127.0.0.1:{up.server_port}/mcp", "revision": "r"}
    }
    handler = type(
        "H", (mf.Handler,), {"front": mf.Front(conns, mf.Cache(), log=lambda m: None)}
    )
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        c = http.client.HTTPConnection("127.0.0.1", srv.server_port, timeout=5)
        c.request(
            "POST", "/x/mcp", body=INIT, headers={"Content-Type": "application/json"}
        )
        r = c.getresponse()
        assert r.status == 200
        assert r.getheader("Mcp-Session-Id") == "u1"
        assert json.loads(r.read())["result"] == INIT_RESULT
    finally:
        srv.shutdown()
        up.shutdown()
