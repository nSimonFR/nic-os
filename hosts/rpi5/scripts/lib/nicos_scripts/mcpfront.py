"""mcp-front: one always-on MCP front for Aperture's sleepy connectors.

    POST | GET | DELETE /<connector>/mcp  ->  that connector's upstream URL

Aperture re-lists every connector (initialize, tools/list) about hourly and
after each config push. Behind a socket-activated proxy each listing boots the
backend: 11-15 services and ~2 GB of memory peaks per wave (2026-12-08).

The front answers initialize, notifications, ping and the list methods from the
last answers the backend gave, under a session of its own. Anything else
(tools/call, a paginated list, a server stream) opens a backend session on the
first need, which is what wakes the backend. Without a usable cache the front
is a plain pass-through and records what it relays: no cache yet, another
server revision, older than MAX_AGE_SEC, another protocol version, or the
backend answered within LIVE_SEC (awake anyway, so the refresh is free). A
cached listing is served only to a caller with the credentials that recorded it.

Env: MCP_FRONT_HOST (127.0.0.1), MCP_FRONT_PORT, MCP_FRONT_CONFIG (a JSON file
{"<id>": {"upstream": url, "revision": str}}), STATE_DIRECTORY (cache files).
"""

import hashlib
import http.client
import http.server
import json
import os
import sys
import threading
import time
import urllib.parse
import uuid
from dataclasses import dataclass, field
from pathlib import Path

from .logs import logger
from .secrets import env_int, env_str

log = logger("mcp-front", lambda: sys.stderr)

LIST_METHODS = (
    "tools/list",
    "prompts/list",
    "resources/list",
    "resources/templates/list",
)
LIVE_SEC = 300
MAX_AGE_SEC = 3 * 86400
SESSION_IDLE_SEC = 86400
CAPTURE_SEC = 600
UPSTREAM_TIMEOUT = 300
# Never relayed: hop-by-hop, or set again for the other side.
DROP = {
    "connection",
    "keep-alive",
    "proxy-connection",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
    "mcp-session-id",
}


@dataclass
class Response:
    status: int
    headers: list = field(default_factory=list)
    # bytes, or an iterator of byte chunks (relayed with chunked encoding).
    body: object = b""


@dataclass(frozen=True)
class Config:
    host: str = "127.0.0.1"
    port: int = 0
    connectors: dict = field(default_factory=dict)
    state_dir: str = ""

    @classmethod
    def from_env(cls, env=None):
        path = env_str("MCP_FRONT_CONFIG", "", env)
        return cls(
            host=env_str("MCP_FRONT_HOST", cls.host, env),
            port=env_int("MCP_FRONT_PORT", 0, env),
            connectors=json.loads(Path(path).read_text()) if path else {},
            state_dir=env_str("STATE_DIRECTORY", "", env),
        )


class Upstream:
    """One HTTP(S) exchange with an upstream; the body is read once."""

    def __init__(self, url, method, headers, body, timeout=UPSTREAM_TIMEOUT):
        u = urllib.parse.urlsplit(url)
        cls = (
            http.client.HTTPSConnection
            if u.scheme == "https"
            else http.client.HTTPConnection
        )
        self.conn = cls(u.hostname, u.port, timeout=timeout)
        path = u.path + (f"?{u.query}" if u.query else "")
        self.conn.request(method, path, body=body or None, headers=headers)
        self.resp = self.conn.getresponse()
        self.status = self.resp.status
        self.headers = self.resp.getheaders()

    def header(self, name):
        return self.resp.getheader(name)

    def read(self):
        try:
            return self.resp.read()
        finally:
            self.close()

    def chunks(self):
        try:
            while chunk := self.resp.read1(65536):
                yield chunk
        finally:
            self.close()

    def close(self):
        self.conn.close()


def sse_events(text):
    """The data of each complete SSE event, its `data:` lines joined."""
    events, data = [], []
    for line in text.split("\n")[:-1]:
        line = line.removesuffix("\r")
        if line.startswith("data:"):
            data.append(line[5:].removeprefix(" "))
        elif not line and data:
            events.append("\n".join(data))
            data = []
    return events


def rpc_messages(content_type, body):
    """JSON-RPC objects in a response body, JSON or an SSE stream."""
    text = body.decode("utf-8", "replace")
    if "text/event-stream" in (content_type or ""):
        chunks = sse_events(text if text.endswith("\n") else text + "\n")
    else:
        chunks = [text]
    out = []
    for chunk in chunks:
        try:
            msg = json.loads(chunk)
        except ValueError:
            continue
        out.extend(
            m for m in (msg if isinstance(msg, list) else [msg]) if isinstance(m, dict)
        )
    return out


def parse(body):
    try:
        return json.loads(body) if body else None
    except ValueError:
        return None


def is_request(msg, method=None):
    return (
        isinstance(msg, dict)
        and "id" in msg
        and isinstance(msg.get("method"), str)
        and (method is None or msg["method"] == method)
    )


def result_for(messages, rid):
    for m in messages:
        if m.get("id") == rid and isinstance(m.get("result"), dict):
            return m["result"]
    return None


def reply(rid, result, sid):
    body = json.dumps({"jsonrpc": "2.0", "id": rid, "result": result}).encode()
    return Response(
        200, [("Content-Type", "application/json"), ("Mcp-Session-Id", sid)], body
    )


def auth_key(headers):
    """SHA-256 of the credential headers, so a cache is served only to its owner."""
    creds = sorted(
        (k.lower(), v)
        for k, v in headers
        if k.lower() in ("authorization", "x-api-key")
    )
    return hashlib.sha256(json.dumps(creds).encode()).hexdigest()


def forwarded(headers, sid=None):
    out = {k: v for k, v in headers if k.lower() not in DROP}
    if sid:
        out["Mcp-Session-Id"] = sid
    return out


def relayed(headers, sid=None):
    out = [(k, v) for k, v in headers if k.lower() not in DROP]
    if sid:
        out.append(("Mcp-Session-Id", sid))
    return out


class Cache:
    """Per connector: {"revision", "saved", "protocolVersion", "initialize", "lists"}."""

    def __init__(self, state_dir=""):
        self.dir = Path(state_dir) if state_dir else None
        self.mem = {}
        self.lock = threading.Lock()

    def get(self, cid):
        with self.lock:
            if cid not in self.mem:
                self.mem[cid] = None
                if self.dir:
                    try:
                        self.mem[cid] = json.loads(
                            (self.dir / f"{cid}.json").read_text()
                        )
                    except (OSError, ValueError):
                        pass
            return self.mem[cid]

    def put(self, cid, entry):
        with self.lock:
            self.mem[cid] = entry
            if self.dir:
                tmp = self.dir / f"{cid}.json.tmp"
                tmp.write_text(json.dumps(entry))
                os.replace(tmp, self.dir / f"{cid}.json")


class Front:
    def __init__(self, connectors, cache, send=Upstream, clock=time.time, log=log):
        self.connectors, self.cache, self.send, self.clock, self.log = (
            connectors,
            cache,
            send,
            clock,
            log,
        )
        self.lock = threading.Lock()
        self.sessions = {}  # front session id -> session dict
        self.captures = {}  # (connector, upstream session id) -> partial cache entry
        self.live = {}  # connector -> last time its upstream answered

    # ── routing ────────────────────────────────────────────────────────────
    def handle(self, method, path, headers, body):
        parts = urllib.parse.urlsplit(path).path.strip("/").split("/")
        cid = parts[0] if len(parts) == 2 and parts[1] == "mcp" else None
        conn = self.connectors.get(cid)
        if conn is None:
            return Response(
                404, [("Content-Type", "text/plain")], b"unknown connector\n"
            )
        sid = next((v for k, v in headers if k.lower() == "mcp-session-id"), None)
        with self.lock:
            sess = self.sessions.get(sid) if sid else None
        msg = parse(body) if method == "POST" else None
        if sess is not None and sess["cid"] == cid:
            sess["t"] = self.clock()
            return self.in_session(cid, conn, sess, sid, method, headers, body, msg)
        if is_request(msg, "initialize") and self.usable(cid, conn, msg, headers):
            return self.open_session(cid, msg, headers)
        return self.passthrough(cid, conn, method, headers, body, msg, sid)

    def usable(self, cid, conn, init, headers):
        entry = self.cache.get(cid)
        now = self.clock()
        return bool(
            entry
            and entry.get("revision") == conn.get("revision")
            and entry.get("auth") == auth_key(headers)
            and now - entry.get("saved", 0) < MAX_AGE_SEC
            and entry.get("protocolVersion")
            == (init.get("params") or {}).get("protocolVersion")
            and "tools/list" in entry.get("lists", {})
            and now - self.live.get(cid, 0) >= LIVE_SEC
        )

    # ── cached sessions ────────────────────────────────────────────────────
    def open_session(self, cid, msg, headers):
        fsid = uuid.uuid4().hex
        now = self.clock()
        with self.lock:
            for k in [
                k for k, s in self.sessions.items() if now - s["t"] > SESSION_IDLE_SEC
            ]:
                del self.sessions[k]
            self.sessions[fsid] = {
                "cid": cid,
                "init": msg,
                "headers": forwarded(headers),
                "backend": None,
                "t": now,
            }
        self.log(f"{cid}: initialize from cache")
        return reply(msg["id"], self.cache.get(cid)["initialize"], fsid)

    def in_session(self, cid, conn, sess, fsid, method, headers, body, msg):
        if method == "DELETE":
            with self.lock:
                self.sessions.pop(fsid, None)
            if sess["backend"]:
                try:
                    self.send(
                        conn["upstream"],
                        "DELETE",
                        forwarded(headers, sess["backend"]),
                        b"",
                    ).read()
                except OSError:
                    pass
            return Response(200)
        if method == "GET":
            return Response(405, [("Allow", "POST, DELETE")])
        if isinstance(msg, dict) and "id" not in msg and not sess["backend"]:
            return Response(202)
        if is_request(msg, "ping"):
            return reply(msg["id"], {}, fsid)
        if is_request(msg, "initialize"):
            return reply(msg["id"], self.cache.get(cid)["initialize"], fsid)
        if is_request(msg) and msg["method"] in LIST_METHODS:
            params = msg.get("params") or {}
            cached = self.cache.get(cid).get("lists", {}).get(msg["method"])
            if cached is not None and not params.get("cursor"):
                self.log(f"{cid}: {msg['method']} from cache")
                return reply(msg["id"], cached, fsid)
        return self.via_backend(cid, conn, sess, fsid, headers, body, msg)

    def open_backend(self, cid, conn, sess):
        init = json.dumps(sess["init"]).encode()
        up = self.send(conn["upstream"], "POST", sess["headers"], init)
        up.read()
        self.mark_live(cid, up.status)
        if up.status >= 300:
            raise OSError(f"backend initialize: HTTP {up.status}")
        bsid = up.header("Mcp-Session-Id")
        note = json.dumps(
            {"jsonrpc": "2.0", "method": "notifications/initialized"}
        ).encode()
        self.send(
            conn["upstream"], "POST", forwarded(sess["headers"].items(), bsid), note
        ).read()
        sess["backend"] = bsid or ""
        self.log(f"{cid}: backend session opened")

    def via_backend(self, cid, conn, sess, fsid, headers, body, msg):
        for attempt in (1, 2):
            try:
                if sess["backend"] is None:
                    self.open_backend(cid, conn, sess)
                up = self.send(
                    conn["upstream"], "POST", forwarded(headers, sess["backend"]), body
                )
            except OSError as e:
                self.log(f"{cid}: backend unreachable ({e})")
                return Response(
                    502, [("Content-Type", "text/plain")], b"backend unreachable\n"
                )
            self.mark_live(cid, up.status)
            if up.status == 404 and sess["backend"] and attempt == 1:
                up.read()
                sess["backend"] = None  # the backend restarted: its session is gone
                continue
            return Response(up.status, relayed(up.headers, fsid), up.chunks())
        raise AssertionError("unreachable")

    # ── pass-through, recording what it relays ─────────────────────────────
    def passthrough(self, cid, conn, method, headers, body, msg, sid):
        try:
            up = self.send(conn["upstream"], method, forwarded(headers, sid), body)
        except OSError as e:
            self.log(f"{cid}: upstream unreachable ({e})")
            return Response(
                502, [("Content-Type", "text/plain")], b"upstream unreachable\n"
            )
        self.mark_live(cid, up.status)
        records = is_request(msg, "initialize") or (
            is_request(msg) and msg["method"] in LIST_METHODS
        )
        if not records or up.status != 200:
            return Response(
                up.status, relayed(up.headers, up.header("Mcp-Session-Id")), up.chunks()
            )
        data = up.read()
        result = result_for(rpc_messages(up.header("Content-Type"), data), msg["id"])
        if result is not None:
            self.record(
                cid, conn, msg, result, up.header("Mcp-Session-Id") or sid, headers
            )
        return Response(
            up.status, relayed(up.headers, up.header("Mcp-Session-Id")), data
        )

    def record(self, cid, conn, msg, result, usid, headers):
        now = self.clock()
        key = (cid, usid)
        with self.lock:
            for k in [
                k for k, c in self.captures.items() if now - c["t"] > CAPTURE_SEC
            ]:
                del self.captures[k]
            if msg["method"] == "initialize":
                self.captures[key] = {
                    "revision": conn.get("revision"),
                    "auth": auth_key(headers),
                    "protocolVersion": (msg.get("params") or {}).get("protocolVersion"),
                    "initialize": result,
                    "lists": {},
                    "t": now,
                }
                return
            cap = self.captures.get(key)
            if (
                cap is None
                or (msg.get("params") or {}).get("cursor")
                or result.get("nextCursor")
            ):
                return
            cap["lists"][msg["method"]] = result
            cap["t"] = now
            if "tools/list" in cap["lists"]:
                entry = {k: v for k, v in cap.items() if k != "t"}
                entry["saved"] = now
        if "tools/list" in cap["lists"]:
            self.cache.put(cid, entry)
            self.log(
                f"{cid}: cached {len(result.get('tools', []))} tools"
                if msg["method"] == "tools/list"
                else f"{cid}: cached {msg['method']}"
            )

    def mark_live(self, cid, status):
        if status < 500:
            self.live[cid] = self.clock()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    front = None

    def _body(self):
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            out = b""
            while size := int(self.rfile.readline().split(b";")[0].strip() or b"0", 16):
                out += self.rfile.read(size)
                self.rfile.readline()
            self.rfile.readline()
            return out
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def _serve(self):
        resp = self.front.handle(
            self.command, self.path, list(self.headers.items()), self._body()
        )
        self.send_response(resp.status)
        for k, v in resp.headers:
            self.send_header(k, v)
        if resp.status in (204, 304):
            self.end_headers()
            close = getattr(resp.body, "close", None)
            if close:
                close()
            return
        if isinstance(resp.body, bytes):
            self.send_header("Content-Length", str(len(resp.body)))
            self.end_headers()
            self.wfile.write(resp.body)
            return
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        try:
            for chunk in resp.body:
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
            self.wfile.write(b"0\r\n\r\n")
        except OSError:
            self.close_connection = True
        finally:
            close = getattr(resp.body, "close", None)
            if close:
                close()

    do_GET = do_POST = do_DELETE = _serve

    def log_message(self, *args):
        pass


def serve(cfg, front):
    handler = type("FrontHandler", (Handler,), {"front": front})
    server = http.server.ThreadingHTTPServer((cfg.host, cfg.port), handler)
    server.daemon_threads = True
    log(f"listening on {cfg.host}:{cfg.port} for {', '.join(sorted(cfg.connectors))}")
    server.serve_forever()


def main(argv=None, env=None):
    del argv
    cfg = Config.from_env(env)
    if not cfg.port or not cfg.connectors:
        log("MCP_FRONT_PORT and MCP_FRONT_CONFIG are required")
        return 1
    serve(cfg, Front(cfg.connectors, Cache(cfg.state_dir)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
