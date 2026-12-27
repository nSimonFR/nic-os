"""Send the same synthetic traffic through mitmdump and native-mitm and compare what
the origin received, what the client received and the files left behind.

  nix run .#native-mitm.compare
"""

import base64
import concurrent.futures as cf
import gzip
import hashlib
import json
import os
import re
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

A = "4088e70f-11d7-44e8-9253-15d89fa975dc"
B = "02dfeb2e-6872-4979-b08d-92db2f770899"
SECRET = "synthetic-s3cr3t"
RECORDS = {}
LOCK = threading.Lock()
WS_KEY = base64.b64encode(b"synthetic-key-16").decode()


def digest(b):
    b = bytes(b)
    return (
        b.decode()
        if len(b) < 700 and b.isascii()
        else f"{len(b)}:{hashlib.sha256(b).hexdigest()[:16]}"
    )


def record(case, **kw):
    with LOCK:
        RECORDS.setdefault(case, []).append(kw)


# ── HTTP/1 by hand, so header bytes are seen as sent ─────────────────────────


class Reader:
    def __init__(self, sock):
        self.s, self.b = sock, b""

    def more(self):
        d = self.s.recv(65536)
        self.b += d
        return d

    def until(self, sep):
        while sep not in self.b:
            if not self.more():
                raise EOFError(self.b[:80])
        out, self.b = self.b.split(sep, 1)
        return out

    def exactly(self, n):
        while len(self.b) < n:
            if not self.more():
                raise EOFError("short body")
        out, self.b = self.b[:n], self.b[n:]
        return out

    def head(self):
        first, *lines = self.until(b"\r\n\r\n").decode("latin1").split("\r\n")
        return first, [tuple(x.split(": ", 1)) if ": " in x else (x, "") for x in lines]

    def body(self, headers, on_chunk=lambda c: None, eof=False):
        h = {k.lower(): v for k, v in headers}
        out = b""
        if h.get("transfer-encoding") == "chunked":
            while n := int(self.until(b"\r\n"), 16):
                c = self.exactly(n)
                self.exactly(2)
                on_chunk(c)
                out += c
            while self.until(b"\r\n"):
                pass
            return out, "chunked"
        if "content-length" in h:
            n = int(h["content-length"])
            while len(out) < n:
                c = self.b[: n - len(out)] or self.more()[: n - len(out)]
                if not c:
                    raise EOFError("short body")
                self.b = self.b[len(c) :]
                on_chunk(c)
                out += c
            return out, "length"
        if eof:
            while self.b or self.more():
                on_chunk(self.b)
                out, self.b = out + self.b, b""
            return out, "eof"
        return b"", "none"


# ── Origins ──────────────────────────────────────────────────────────────────

GZ = gzip.compress(b"hello " * 50, mtime=0)
SSE = [f"data: {i}\n\n".encode() for i in range(4)]


def respond(path):
    """(status, headers, chunks, seconds between chunks)"""
    p = path.split("?")[0]
    if p == "/sse" or p in ("/v1/messages", "/api/v1/chat/completions"):
        return 200, [("Content-Type", "text/event-stream; charset=utf-8")], SSE, 0.15
    if p == "/endless":
        return 200, [("Content-Type", "text/event-stream")], SSE * 1000, 0.1
    if p == "/gzip":
        return 200, [("Content-Encoding", "gzip"), ("ETag", '"x"')], [GZ], 0
    if p == "/headers":
        h = [("Set-Cookie", "a=1; Path=/"), ("Set-Cookie", "b=2"), ("X-MiXeD", "Kept")]
        return 200, h + [("Date", "Mon, 01 Jan 2024 00:00:00 GMT")], [b"{}"], 0
    if p == "/404":
        return 404, [("Content-Type", "application/json")], [b'{"error":"x"}'], 0
    if p in ("/204", "/304"):
        return int(p[1:]), [("X-A", "b")], [], 0
    if p == "/slow":
        return 200, [], [b"slow"], 1.5
    if p == "/reset":
        return 200, [], [b"partial"], 0
    if p == "/big":
        return 200, [], [bytes(range(256)) * 4096] * 8, 0
    return 200, [("Content-Type", "text/plain")], [b"ok"], 0


def ws_frame(op, data, mask=None, rsv=0):
    n = len(data)
    f = bytes([0x80 | rsv | op])
    m = 0x80 if mask else 0
    f += bytes([m | n]) if n < 126 else bytes([m | 126]) + n.to_bytes(2, "big")
    if mask:
        f += mask
        data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
    return f + data


def ws_read(r):
    a, b = r.exactly(2)
    n = b & 127
    if n == 126:
        n = int.from_bytes(r.exactly(2), "big")
    mask = r.exactly(4) if b & 128 else None
    d = r.exactly(n)
    if mask:
        d = bytes(x ^ mask[i % 4] for i, x in enumerate(d))
    return a & 15, bool(a & 0x40), d


def deflate(z, s):
    return (z.compress(s) + z.flush(zlib.Z_SYNC_FLUSH))[:-4]


LOGIN_OK = json.dumps(
    [
        '{"msg":"result","id":"1","result":{"id":"U1","token":"%s","type":"resume"}}'
        % SECRET
    ]
).encode()


def ws_origin(sock, r, case, headers):
    h = {k.lower(): v for k, v in headers}
    accept = base64.b64encode(
        hashlib.sha1(
            (h["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()
        ).digest()
    ).decode()
    comp = "permessage-deflate" in h.get("sec-websocket-extensions", "")
    sock.sendall(
        (
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {accept}\r\n"
            + ("Sec-WebSocket-Extensions: permessage-deflate\r\n" if comp else "")
            + "\r\n"
        ).encode()
    )
    inf, z = zlib.decompressobj(-15), zlib.compressobj(wbits=-15)

    def send(s):
        sock.sendall(ws_frame(1, deflate(z, s) if comp else s, rsv=0x40 if comp else 0))

    send(b"o")
    got = []
    while True:
        op, rsv, d = ws_read(r)
        if op == 8:
            break
        got.append((inf.decompress(d + b"\0\0\xff\xff") if rsv else d).decode())
        send(b"a" + LOGIN_OK)
        send(b"done")
    record(case, ws_messages=got)
    sock.sendall(ws_frame(8, d))


def h1_origin(sock, name):
    r = Reader(sock)
    while True:
        try:
            first, headers = r.head()
        except (EOFError, OSError):
            return
        method, path, version = first.split(" ")
        case = dict((k.lower(), v) for k, v in headers).get("x-case", path)
        if any(k.lower() == "upgrade" for k, _ in headers):
            record(case, origin=name, first=first, headers=headers)
            return ws_origin(sock, r, case, headers)
        if path == "/early-close":
            sock.close()
            return
        body, framing = r.body(headers)
        record(
            case,
            origin=name,
            first=first,
            headers=headers,
            body=digest(body),
            framing=framing,
        )
        status, h, chunks, gap = respond(path)
        if path == "/closed":
            sock.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nuntil the end")
            return
        if path == "/http10":
            sock.sendall(b"HTTP/1.0 200 Fine\r\nX-Old: 1\r\n\r\nold")
            return
        if path == "/reset":
            sock.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial")
            time.sleep(0.1)
            return
        head = f"HTTP/1.1 {status} Synthetic\r\n" + "".join(
            f"{k}: {v}\r\n" for k, v in h
        )
        if status in (204, 304):
            sock.sendall((head + "\r\n").encode())
            continue
        if path == "/slow":
            time.sleep(gap)
        if gap and len(chunks) > 1:
            sock.sendall((head + "Transfer-Encoding: chunked\r\n\r\n").encode())
            for i, c in enumerate(chunks):
                try:
                    sock.sendall(b"%x\r\n%s\r\n" % (len(c), c))
                    sock.settimeout(gap)
                    if sock.recv(1) == b"":
                        raise ConnectionError
                except TimeoutError:
                    pass
                except OSError:
                    return record(case, cancelled=True)
            sock.settimeout(None)
            sock.sendall(b"0\r\n\r\n")
            continue
        data = b"".join(chunks)
        sock.sendall((head + f"Content-Length: {len(data)}\r\n\r\n").encode())
        if method != "HEAD":
            sock.sendall(data)


def h2_origin(sock, name):
    import h2.config
    import h2.connection
    import h2.events as ev

    c = h2.connection.H2Connection(
        h2.config.H2Configuration(client_side=False, header_encoding="latin1")
    )
    lock, windows, live = threading.RLock(), threading.Event(), {}
    c.initiate_connection()
    c.increment_flow_control_window(1 << 28)
    sock.sendall(c.data_to_send())

    def flush():
        with lock:
            if d := c.data_to_send():
                sock.sendall(d)

    def answer(sid, headers, body):
        h = dict(headers)
        path, case = h[":path"], h.get("x-case", h[":path"])
        record(case, origin=name, headers=headers, body=digest(body))
        status, rh, chunks, gap = respond(path)
        if h[":method"] == "HEAD":
            chunks = []
        try:
            if path == "/slow":
                time.sleep(gap)
            with lock:
                hs = [(":status", str(status))] + [(k.lower(), v) for k, v in rh]
                c.send_headers(sid, hs, end_stream=not chunks)
            flush()
            for i, ch in enumerate(chunks):
                while ch:
                    if sid not in live:
                        return record(case, cancelled=True)
                    with lock:
                        n = min(
                            c.local_flow_control_window(sid),
                            c.max_outbound_frame_size,
                            len(ch),
                        )
                        if n:
                            c.send_data(sid, ch[:n])
                            windows.clear()
                    ch = ch[n:]
                    flush()
                    if not n:
                        windows.wait(1)
                if gap and len(chunks) > 1:
                    time.sleep(gap)
            if path == "/reset":
                time.sleep(0.1)
                with lock:
                    c.reset_stream(sid, 2)
            elif chunks:
                with lock:
                    c.end_stream(sid)
            flush()
        except (OSError, h2.exceptions.ProtocolError):
            record(case, cancelled=True)

    reqs = {}
    while True:
        try:
            d = sock.recv(65536)
        except OSError:
            d = b""
        if not d:
            live.clear()
            return
        with lock:
            events = c.receive_data(d)
        for e in events:
            if isinstance(e, ev.RequestReceived):
                reqs[e.stream_id] = [e.headers, b""]
                live[e.stream_id] = True
                with lock:
                    c.increment_flow_control_window(1 << 28, e.stream_id)
            elif isinstance(e, ev.DataReceived):
                reqs[e.stream_id][1] += e.data
            elif isinstance(e, ev.StreamEnded):
                threading.Thread(
                    target=answer,
                    args=(e.stream_id, *reqs.pop(e.stream_id)),
                    daemon=True,
                ).start()
            elif isinstance(e, ev.StreamReset):
                live.pop(e.stream_id, None)
            elif isinstance(e, ev.WindowUpdated):
                windows.set()
        flush()


def listen(ip, port, pem, name, alpn=("h2", "http/1.1")):
    s = socket.create_server((ip, port), backlog=128)
    ctx = None
    if pem:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(pem)
        ctx.set_alpn_protocols(list(alpn))

    def one(c):
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        if name == "echo":  # greets, then returns every byte it gets
            c.sendall(b"220 hi\r\n")
            while d := c.recv(65536):
                c.sendall(d)
            return c.close()
        try:
            if ctx:
                c = ctx.wrap_socket(c, server_side=True)
            (h2_origin if ctx and c.selected_alpn_protocol() == "h2" else h1_origin)(
                c, name
            )
        except (OSError, EOFError, ValueError):
            pass
        finally:
            c.close()

    def loop():
        while True:
            c, _ = s.accept()
            threading.Thread(target=one, args=(c,), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()


# ── Client ───────────────────────────────────────────────────────────────────


def timed(chunks, t0):
    return {
        "chunks": len(chunks),
        "first_ms": round((chunks[0] - t0) * 1000) if chunks else None,
    }


class H1:
    def __init__(self, sock):
        self.s, self.r = sock, Reader(sock)

    def request(
        self,
        method,
        host,
        path,
        headers=(),
        body=None,
        chunked=False,
        stop=False,
        expect=False,
    ):
        h = [("Host", host), *headers]
        if chunked:
            h.append(("Transfer-Encoding", "chunked"))
        elif body is not None:
            h.append(("Content-Length", str(len(body))))
        if expect:
            h.append(("Expect", "100-continue"))
        head = (
            f"{method} {path} HTTP/1.1\r\n"
            + "".join(f"{k}: {v}\r\n" for k, v in h)
            + "\r\n"
        )
        self.s.sendall(head.encode())
        interim = None
        if expect:
            interim = self.r.head()[0]
        if chunked:
            for i in range(0, len(body), 1000):
                c = body[i : i + 1000]
                self.s.sendall(b"%x\r\n%s\r\n" % (len(c), c))
            self.s.sendall(b"0\r\n\r\n")
        elif body:
            self.s.sendall(body)
        t0, at = time.time(), []
        first, rh = self.r.head()
        out = {
            "first": first,
            "headers": rh,
            "header_ms": round((time.time() - t0) * 1000),
        }
        if interim:
            out["interim"] = interim
        if stop:
            self.r.more()
            self.s.close()
            return out
        try:
            if method != "HEAD" and first.split()[1] not in ("204", "304", "101"):
                b, framing = self.r.body(rh, lambda c: at.append(time.time()), eof=True)
                out |= {"body": digest(b), "framing": framing, **timed(at, t0)}
        except (EOFError, OSError):
            out["truncated"] = True
        return out


class H2:
    def __init__(self, sock):
        import h2.config
        import h2.connection

        self.s = sock
        self.c = h2.connection.H2Connection(
            h2.config.H2Configuration(header_encoding="latin1")
        )
        self.c.initiate_connection()
        self.c.increment_flow_control_window(1 << 28)
        self.s.sendall(self.c.data_to_send())

    def request(self, method, host, path, headers=(), body=None, stop=False, **_):
        return self.many([(method, host, path, headers, body)], stop)[0]

    def many(self, reqs, stop=False):
        import h2.events as ev

        t0, out, pend = time.time(), {}, {}
        for method, host, path, headers, body in reqs:
            sid = self.c.get_next_available_stream_id()
            h = [
                (":method", method),
                (":scheme", "https"),
                (":authority", host),
                (":path", path),
            ]
            h += [(k.lower(), v) for k, v in headers]
            if body is not None:
                h.append(("content-length", str(len(body))))
            self.c.send_headers(sid, h, end_stream=not body)
            self.c.increment_flow_control_window(1 << 28, sid)
            out[sid] = {"b": b"", "at": []}
            if body:
                pend[sid] = body
        done = set()
        while len(done) < len(out):
            for sid, b in list(pend.items()):
                while b and (
                    n := min(
                        self.c.local_flow_control_window(sid),
                        self.c.max_outbound_frame_size,
                        len(b),
                    )
                ):
                    self.c.send_data(sid, b[:n], end_stream=n == len(b))
                    b = b[n:]
                pend[sid] = b
                if not b:
                    del pend[sid]
            self.s.sendall(self.c.data_to_send())
            try:
                d = self.s.recv(65536)
            except ssl.SSLError as e:
                d, out[max(out)]["error"] = b"", str(e)
            if not d:
                for sid in set(out) - done:
                    out[sid]["truncated"] = True
                break
            for e in self.c.receive_data(d):
                sid = getattr(e, "stream_id", None)
                if isinstance(e, ev.ResponseReceived):
                    out[sid]["headers"] = e.headers
                    out[sid]["header_ms"] = round((time.time() - t0) * 1000)
                elif isinstance(e, ev.DataReceived) and e.data:
                    out[sid]["b"] += e.data
                    out[sid]["at"].append(time.time())
                    if stop:
                        self.s.close()
                        return [out[sid] | {"b": None, "at": None}]
                elif isinstance(e, ev.StreamEnded):
                    done.add(sid)
                elif isinstance(e, ev.StreamReset):
                    out[sid]["truncated"] = True
                    done.add(sid)
        for o in out.values():
            o |= {"body": digest(o.pop("b")), **timed(o.pop("at"), t0)}
        return list(out.values())


def messages(sid, parent=None):
    text = (
        "This session is being continued from a previous conversation that ran out of context. "
        f"… read the full transcript at: /x/{parent}.jsonl"
        if parent
        else "hé"
    )
    user = json.dumps({"device_id": "d", "session_id": sid})
    return json.dumps(
        {
            "messages": [{"role": "user", "content": [{"type": "text", "text": text}]}],
            "metadata": {"user_id": user},
        },
        ensure_ascii=False,
        separators=(",", ":"),
    ).encode()


def run(which, repo, native):
    from lab import HOSTS, SHIM_PORT, TPROXY_PORT, Lab

    out = {}
    with tempfile.TemporaryDirectory() as tmp:
        lab = Lab(Path(tmp))
        for h, ip in HOSTS.items():
            if not h.startswith("dead"):
                alpn = ("http/1.1",) if h == "plus.arkose.com" else ("h2", "http/1.1")
                listen(ip, 443, f"{tmp}/{h}.pem", h, alpn)
        listen("127.0.0.1", 4001, None, "gate")
        listen(HOSTS["other.test"], 80, None, "other-http")
        listen(HOSTS["other.test"], 22, None, "echo")
        lab.start_proxies(which, repo, native)

        def tunnel(target):
            s = lab.connect("127.0.0.1", SHIM_PORT)
            s.sendall(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n".encode())
            head = b""
            while not head.endswith(b"\r\n\r\n"):  # what follows belongs to the peer
                head += s.recv(1) or b"\r\n\r\n"
            return s, head.decode().split("\r\n")[0]

        def shim(
            host="api.anthropic.com", alpn=("h2", "http/1.1"), ca=None, target=None
        ):
            s, first = tunnel(target or f"{host}:443")
            assert first.split()[1] == "200", first
            t = lab.client_tls(s, ca or lab.cas["shim"], host, list(alpn))
            return (H2 if t.selected_alpn_protocol() == "h2" else H1)(t)

        def tail(host, alpn=("h2", "http/1.1"), ca=None, sni=True):
            s = lab.connect(HOSTS[host], 443, "client")
            t = lab.client_tls(s, ca or lab.cas["tailnet"], host, list(alpn), sni)
            return (H2 if t.selected_alpn_protocol() == "h2" else H1)(t)

        cases = {}

        def case(f):
            cases[f.__name__] = f
            return f

        def simple(name, connect, host, method, path, headers=(), body=None, **kw):
            for v in ("h1", "h2"):

                def go(v=v):
                    n = f"{name}/{v}"
                    c = connect(
                        host, ("http/1.1",) if v == "h1" else ("h2", "http/1.1")
                    )
                    return c.request(
                        method, host, path, [("X-Case", n), *headers], body, **kw
                    )

                cases[f"{name}/{v}"] = go

        api, lyd, orr = "api.anthropic.com", "lc.lydia-app.com", "openrouter.ai"
        auth = [("Authorization", f"Bearer {SECRET}"), ("x-api-key", SECRET)]
        up = os.urandom(0) + bytes(range(256)) * 16384
        for where, conn, host in (("shim", shim, api), ("tailnet", tail, lyd)):
            for p in (
                "headers",
                "gzip",
                "404",
                "204",
                "304",
                "sse",
                "slow",
                "reset",
                "big",
                "closed",
                "http10",
            ):
                if p in ("closed", "http10"):
                    cases[f"{where}-{p}/h1"] = (
                        lambda p=p, conn=conn, host=host, where=where: conn(
                            host, ("http/1.1",)
                        ).request("GET", host, f"/{p}", [("X-Case", f"{where}-{p}/h1")])
                    )
                else:
                    simple(f"{where}-{p}", conn, host, "GET", f"/{p}")
            simple(f"{where}-head", conn, host, "HEAD", "/x")
            simple(
                f"{where}-upload",
                conn,
                host,
                "POST",
                "/up",
                [("Content-Encoding", "br")],
                up,
            )
            simple(
                f"{where}-odd",
                conn,
                host,
                "DELETE",
                "/a%20b//c?q=%C3%A9&x=[1]&y",
                [("X-Dup", "1"), ("X-Dup", "2"), ("cookie", "a=1"), ("cookie", "b=2")],
            )
            simple(f"{where}-disconnect", conn, host, "GET", "/endless", stop=True)
            cases[f"{where}-chunked/h1"] = lambda conn=conn, host=host, w=where: conn(
                host, ("http/1.1",)
            ).request(
                "POST",
                host,
                "/c",
                [("X-Case", f"{w}-chunked/h1")],
                b"z" * 5000,
                chunked=True,
            )
            cases[f"{where}-expect/h1"] = lambda conn=conn, host=host, w=where: conn(
                host, ("http/1.1",)
            ).request(
                "POST", host, "/c", [("X-Case", f"{w}-expect/h1")], b"zz", expect=True
            )
            cases[f"{where}-noalpn/h1"] = lambda conn=conn, host=host, w=where: conn(
                host, ()
            ).request("GET", host, "/", [("X-Case", f"{w}-noalpn/h1")])

            def reuse(conn=conn, host=host, w=where):
                c = conn(host, ("http/1.1",))
                return [
                    c.request("GET", host, "/r", [("X-Case", f"{w}-reuse")])["first"]
                    for _ in range(3)
                ]

            cases[f"{where}-reuse"] = reuse

            def many(conn=conn, host=host, w=where):
                r = conn(host).many(
                    [
                        ("GET", host, p, [("X-Case", f"{w}-concurrent")], None)
                        for p in ("/slow", "/sse", "/x") * 10
                    ]
                )
                return sorted(x["body"] for x in r)

            cases[f"{where}-concurrent"] = many

        # Aperture
        js = [
            ("Content-Type", "application/json"),
            ("X-Claude-Code-Session-Id", B),
            *auth,
        ]
        for path in (
            "/v1/messages?beta=true",
            "/v1/messages/count_tokens",
            "/v1/complete",
        ):
            simple(f"inference {path}", shim, api, "POST", path, js, messages(A))
        simple("compacted", shim, api, "POST", "/v1/messages", js, messages(B, A))
        simple("bad json", shim, api, "POST", "/v1/messages", js, b"{oops")
        simple(
            "compacted gzip",
            shim,
            api,
            "POST",
            "/v1/messages",
            [*js, ("Content-Encoding", "gzip")],
            gzip.compress(messages(B, A), mtime=0),
        )
        from compression import zstd

        simple(
            "compacted zstd",
            shim,
            api,
            "POST",
            "/v1/messages",
            [*js, ("Content-Encoding", "zstd")],
            zstd.compress(messages(B, A)),
        )
        simple("control plane", shim, api, "GET", "/api/claude_code/settings", auth)

        # OpenRouter
        for p in ("/api/v1/chat/completions", "/api/v1/models?x=1"):
            simple(
                f"gate {p}",
                tail,
                orr,
                "POST",
                p,
                [*auth, ("X-Title", "App"), ("Origin", "https://a.test")],
                b"{}",
            )
        simple(
            "gate preflight",
            tail,
            orr,
            "OPTIONS",
            "/api/v1/responses",
            [("Origin", "https://a.test")],
        )
        simple("openrouter site", tail, orr, "POST", "/api/v1/auth/keys", auth, b"{}")

        # Sumeria
        simple(
            "sumeria",
            tail,
            lyd,
            "GET",
            f"/service/x?k={SECRET}",
            [("auth_token", SECRET), ("public_token", "P"), ("access-token", "X")],
        )

        def ws(comp, conn, host, name):
            c = conn(host, ("http/1.1",))
            ext = "Sec-WebSocket-Extensions: permessage-deflate\r\n" if comp else ""
            c.s.sendall(
                f"GET /websocket HTTP/1.1\r\nHost: {host}\r\nX-Case: {name}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                f"Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {WS_KEY}\r\n{ext}\r\n".encode()
            )
            first, h = c.r.head()
            z, inf = zlib.compressobj(wbits=-15), zlib.decompressobj(-15)
            m = json.dumps(
                [
                    json.dumps(
                        {"msg": "method", "method": "login", "params": [], "id": "1"}
                    )
                ]
            ).encode()
            c.s.sendall(
                ws_frame(1, deflate(z, m) if comp else m, b"abcd", 0x40 if comp else 0)
            )
            got = []
            while not got or got[-1] != "done":
                _, rsv, d = ws_read(c.r)
                got.append((inf.decompress(d + b"\0\0\xff\xff") if rsv else d).decode())
            c.s.sendall(ws_frame(8, b"\x03\xe8", b"abcd"))
            return {
                "first": first,
                "headers": h,
                "got": got,
                "close": ws_read(c.r)[2].hex(),
            }

        cases["arkose ws"] = lambda: ws(False, tail, "plus.arkose.com", "arkose ws")
        cases["shim ws"] = lambda: ws(True, shim, api, "shim ws")

        # Tunnels and failures
        def cert(sock, ca, host):
            t = lab.client_tls(sock, ca, host, ["h2", "http/1.1"])
            return dict(x[0] for x in t.getpeercert()["issuer"])["commonName"]

        origin_ca = f"{tmp}/origin-ca.pem"
        cases["tunnel shim cert"] = lambda: cert(
            tunnel("other.test:443")[0], origin_ca, "other.test"
        )
        cases["tunnel tailnet cert"] = lambda: cert(
            lab.connect(HOSTS["other.test"], 443, "client"), origin_ca, "other.test"
        )

        def relayed():
            bio = ssl.MemoryBIO()
            t = ssl.create_default_context().wrap_bio(
                ssl.MemoryBIO(), bio, server_hostname="other.test"
            )
            try:
                t.do_handshake()
            except ssl.SSLWantReadError:
                pass
            hello, s = bio.read(), tunnel("other.test:22")[0]
            r = Reader(s)
            greeting = r.until(b"\r\n")
            s.sendall(hello)
            same = r.exactly(len(hello)) == hello
            s.shutdown(socket.SHUT_WR)
            return {
                "greeting": greeting.decode(),
                "same bytes": same,
                "end": s.recv(1).hex(),
            }

        cases["relayed ClientHello"] = lambda: [relayed() for _ in range(20)][-1]
        cases["no sni"] = lambda: (
            tail(lyd, ca=origin_ca, sni=False).request(
                "GET", lyd, "/", [("X-Case", "no sni")]
            )
        )["headers"]
        cases["sni not address"] = lambda: shim(target=f"{HOSTS[api]}:443").request(
            "GET", api, "/", [("X-Case", "sni not address")]
        )["body"]

        def attempt(f):
            t0 = time.time()
            try:
                r = f()
            except Exception as e:
                r = type(e).__name__
            return {"result": r, "under_3s": time.time() - t0 < 3}

        cases["pinned shim"] = lambda: attempt(lambda: shim(ca=origin_ca))
        cases["pinned tailnet"] = lambda: attempt(lambda: tail(lyd, ca=origin_ca))
        cases["connect refused"] = lambda: attempt(
            lambda: tunnel("dead.lydia-app.com:443")[1].split()[1]
        )

        def status(host):
            def f():
                r = tail(host).request("GET", host, "/", [("X-Case", f"bad {host}")])
                return dict(r["headers"]).get(":status") or r["first"].split()[1]

            return lambda: attempt(f)

        for h in ("wrongname", "badca", "dead"):
            cases[f"upstream {h}"] = status(f"{h}.lydia-app.com")

        def early():
            c = shim(alpn=("http/1.1",))
            return attempt(
                lambda: c.request("GET", api, "/early-close")["first"].split()[1]
            )

        cases["upstream closes"] = early

        def plain():
            c = H1(lab.connect("127.0.0.1", SHIM_PORT))
            return c.request(
                "GET",
                "other.test",
                "http://other.test/p?q=1",
                [("X-Case", "plain http")],
            )

        cases["plain http"] = plain

        def direct():
            s = lab.connect("127.0.0.1", TPROXY_PORT)
            s.settimeout(3)
            s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\n\r\n")
            return attempt(lambda: s.recv(10) == b"")["under_3s"]

        cases["direct to transparent port"] = direct

        # Order matters for these two: a later request, without the summary.
        first = {k: cases.pop(k) for k in ("compacted/h1", "compacted/h2")}

        def go(item):
            name, f = item
            try:
                return name, f()
            except Exception as e:
                return name, {"exception": repr(e)}

        for item in first.items():
            out.update([go(item)])
        with cf.ThreadPoolExecutor(12) as ex:
            out |= dict(ex.map(go, cases.items()))
        out |= dict(
            [
                go(
                    (
                        "later",
                        lambda: shim(alpn=("http/1.1",)).request(
                            "POST",
                            api,
                            "/v1/messages",
                            [("X-Case", "later"), *js],
                            messages(B),
                        ),
                    )
                )
            ]
        )
        time.sleep(1)
        files = {}
        for f in (
            Path(tmp) / "shim/session-links.json",
            Path("/var/lib/sumeria-mitm/tokens.json"),
            Path("/var/lib/arkose-sync/token.json"),
        ):
            t = (
                re.sub(r'("capturedAt": )[\d.]+', r"\1T", f.read_text())
                if f.exists()
                else None
            )
            files[f.name] = [t, oct(f.stat().st_mode) if f.exists() else None]
        logs = {n: (Path(tmp) / f"{n}.log").read_text() for n in ("shim", "tailnet")}
        lab.stop()
    leaks = {n: SECRET in t for n, t in logs.items()}
    json.dump(
        {"client": out, "origin": RECORDS, "files": files, "secret in log": leaks},
        sys.stdout,
    )
    sys.stdout.flush()
    print("".join(logs.values()), file=sys.stderr)
    os._exit(0)


# ── Comparison ───────────────────────────────────────────────────────────────

TIMING = {"first_ms", "header_ms", "chunks"}


def flat(x, at=""):
    if isinstance(x, dict):
        for k, v in x.items():
            yield from flat(v, f"{at}.{k}")
    elif (
        isinstance(x, list)
        and x
        and all(isinstance(i, list) and len(i) == 2 for i in x)
    ):
        # Header lists: per name, and the order on its own.
        names = {}
        for k, v in x:
            names.setdefault(k, []).append(v)
        for k, v in names.items():
            yield f"{at}[{k}]", v
        yield f"{at}[order]", [k for k, _ in x]
    elif (
        isinstance(x, list)
        and at.startswith(".origin")
        and x
        and isinstance(x[0], dict)
    ):
        for i, v in enumerate(sorted(x, key=lambda r: json.dumps(r, sort_keys=True))):
            yield from flat(v, f"{at}#{i}")
    else:
        yield at, x


def main():
    repo, native, tmp = (
        Path(sys.argv[1]).resolve(),
        sys.argv[2],
        Path(tempfile.mkdtemp()),
    )
    names = ("mitmproxy", "native")
    procs = []
    for n in names:
        cmd = [
            "unshare",
            "-Urnm",
            sys.executable,
            __file__,
            "--run",
            n,
            str(repo),
            native,
        ]
        procs.append(
            subprocess.Popen(
                cmd, stdout=open(tmp / n, "wb"), stderr=open(tmp / f"{n}.log", "wb")
            )
        )
    for p, n in zip(procs, names):
        if p.wait(120):
            sys.exit((tmp / f"{n}.log").read_text()[-4000:])
    res = {n: json.loads((tmp / n).read_text()) for n in names}
    a, b = (dict(flat(res[n])) for n in names)
    diffs, cosmetic = {}, {}
    for k in sorted(a.keys() | b.keys()):
        x, y = a.get(k, "∅"), b.get(k, "∅")
        leaf = k.rsplit(".", 1)[-1]
        if x == y or leaf == "chunks":
            continue
        if (
            leaf in TIMING
            and isinstance(x, int)
            and isinstance(y, int)
            and abs(x - y) < 60
        ):
            continue
        name = re.sub(r"#\d+", "", k)
        if k.endswith("[order]") and isinstance(x, list) and isinstance(y, list):
            low = [sorted(n.lower() for n in v) for v in (x, y)]
            if low[0] == low[1]:
                kind = (
                    "pseudo-header order"
                    if x[4:] == y[4:] and x[0][0] == ":"
                    else "header order or name case"
                )
                cosmetic.setdefault(kind, set()).add(name)
                continue
            x, y = (sorted(set(low[i]) - set(low[1 - i])) for i in (0, 1))
            name = name.replace("[order]", "[names only here]")
        elif re.fullmatch(r"(.*\[)(.*)\]", k):
            same = [
                n
                for n in (a, b)
                for q, v in n.items()
                if q.lower() == k.lower() and q != k and v in (x, y)
            ]
            if same:
                cosmetic.setdefault("header order or name case", set()).add(name)
                continue
        diffs.setdefault(
            (
                re.sub(
                    r"^\.(\w[\w ]*)\.(.*?)(/h[12])?((?:\.(?:headers|body|first)|\.\w+).*)?$",
                    r"\1 …\4\3",
                    name,
                ),
                str(x)[:150],
                str(y)[:150],
            ),
            [],
        ).append(name.split(".")[2] if name.count(".") > 1 else name)
    print(
        f"{len(res['native']['client'])} client cases, {len(a)} values compared, {len(diffs)} kinds of difference"
    )
    for (what, x, y), ks in sorted(diffs.items()):
        ks = sorted(set(ks))
        print(
            f"\n{what}   [{', '.join(ks[:5])}{'…' if len(ks) > 5 else ''}]\n  mitmproxy: {x}\n  native:    {y}"
        )
    for kind, ks in cosmetic.items():
        print(f"\ncosmetic, {kind}: {len(ks)} header lists")
    # Two identical failures would otherwise read as "no difference".
    failed = {
        f"{n}: {k}: {v['exception']}"
        for n in names
        for k, v in res[n]["client"].items()
        if isinstance(v, dict) and "exception" in v
    }
    print("\n".join(["", *sorted(failed)]))
    print(f"\nraw results and logs: {tmp}")
    sys.exit(bool(failed))


if sys.argv[1] == "--run":
    sys.path.insert(0, str(Path(__file__).parent))
    run(sys.argv[2], Path(sys.argv[3]), sys.argv[4])
else:
    main()
