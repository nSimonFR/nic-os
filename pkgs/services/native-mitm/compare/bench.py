"""Memory and speed of mitmdump and native-mitm on the same machine (~1 min).

nix run .#native-mitm.bench
"""

import json
import os
import platform
import socket
import ssl
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

MB = 1 << 20
API, TAIL = "api.anthropic.com", "lc.lydia-app.com"
APERTURE = "ai.gate-mintaka.ts.net"


def nginx(tmp, hosts):
    (tmp / "www").mkdir()
    (tmp / "www/big").write_bytes(os.urandom(MB) * 32)
    servers = "".join(
        f"""
        server {{
          listen {ip}:443 ssl; http2 on;
          ssl_certificate {tmp}/{h}.pem; ssl_certificate_key {tmp}/{h}.pem;
          root {tmp}/www; client_max_body_size 0; client_body_buffer_size 1m;
          location = /big {{ }}
          location / {{ return 200 "{"x" * 1000}"; }}
        }}"""
        for h, ip in hosts.items()
    )
    (tmp / "nginx.conf").write_text(
        f"""daemon off; user root root; worker_processes 4; pid {tmp}/nginx.pid; error_log stderr crit;
        events {{ worker_connections 4096; }}
        http {{ access_log off; keepalive_requests 10000000; client_body_temp_path {tmp};
          proxy_temp_path {tmp}; fastcgi_temp_path {tmp}; uwsgi_temp_path {tmp};
          scgi_temp_path {tmp}; {servers} }}"""
    )
    # Its workers complain about initgroups in a user namespace, harmlessly.
    log = open(tmp / "nginx.log", "wb")
    return subprocess.Popen(
        ["nginx", "-e", "stderr", "-c", f"{tmp}/nginx.conf"], stderr=log
    )


def sse_origin(ip, pem):
    """Each event carries the time it was sent."""
    s = socket.create_server((ip, 443))
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(pem)

    def one(c):
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        c = ctx.wrap_socket(c, server_side=True)
        while c.recv(65536):
            c.sendall(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                b"Transfer-Encoding: chunked\r\n\r\n"
            )
            time.sleep(0.01)
            c.sendall(b"15\r\ndata: %013d\n\n\r\n" % (time.monotonic_ns() // 1000))
            time.sleep(0.01)
            c.sendall(b"0\r\n\r\n")

    def loop():
        while True:
            threading.Thread(target=one, args=(s.accept()[0],), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()


def run(which, repo, native):
    from lab import HOSTS, SHIM_PORT, Lab

    out = {}
    with tempfile.TemporaryDirectory() as t:
        tmp = Path(t)
        lab = Lab(tmp)
        lab.procs.append(nginx(tmp, {h: HOSTS[h] for h in (API, TAIL, APERTURE)}))
        sse = "openrouter.ai"
        sse_origin(HOSTS[sse], tmp / f"{sse}.pem")
        if which == "direct":
            time.sleep(1)
        else:
            lab.start_proxies(which, repo, native)
            time.sleep(1)
            out["idle"] = {n: lab.memory(n)["VmRSS"] for n in lab.pids}
        body = tmp / "body.json"
        user = json.dumps({"session_id": "4088e70f-11d7-44e8-9253-15d89fa975dc"})
        text = "lorem ipsum " * 25000
        body.write_text(
            json.dumps(
                {
                    "messages": [{"role": "user", "content": text}],
                    "metadata": {"user_id": user},
                }
            )
        )
        shim = [] if which == "direct" else ["-x", f"http://127.0.0.1:{SHIM_PORT}"]
        # Direct tailnet traffic skips the REDIRECT by staying in the main namespace.
        ns = [] if which == "direct" else ["nsenter", "--net=/run/netns/client"]

        def oha(*args, via=ns, url=f"https://{TAIL}/"):
            cmd = [*via, "oha", "--no-tui", "--insecure", "--output-format", "json"]
            r = subprocess.run([*cmd, *args, url], capture_output=True, text=True)
            if r.returncode:
                raise SystemExit(r.stderr)
            j = json.loads(r.stdout)
            assert j["summary"]["successRate"] == 1, (args, j["errorDistribution"])
            p, s = j["latencyPercentiles"], j["summary"]
            return {
                "p50": p["p50"] * 1000,
                "p99": p["p99"] * 1000,
                "rps": s["requestsPerSec"],
                "MB/s": s["sizePerSec"] / MB,
            }

        oha("-n", "50", "-c", "1")  # warm-up
        out["keep-alive GET"] = oha("-n", "2000", "-c", "1")
        out["new connection GET"] = oha("-n", "300", "-c", "1", "--disable-keepalive")
        post = ("-m", "POST", "-D", str(body), "-T", "application/json")
        out["300 kB inference POST"] = oha(
            *("-n", "300", "-c", "1", *post, *shim),
            via=[],
            url=f"https://{APERTURE if which == 'direct' else API}/v1/messages",
        )

        c = lab.client_tls(
            lab.connect(HOSTS[sse], 443, None if which == "direct" else "client"),
            tmp / "origin-ca.pem" if which == "direct" else lab.cas["tailnet"],
            sse,
            ["http/1.1"],
        )
        delays = []
        for _ in range(150):
            c.sendall(f"GET /site HTTP/1.1\r\nHost: {sse}\r\n\r\n".encode())
            got = b""
            while b"data: " not in got or len(got.split(b"data: ")[1]) < 13:
                got += c.recv(65536)
            now = time.monotonic_ns() // 1000
            delays.append((now - int(got.split(b"data: ")[1][:13])) / 1000)
            while not got.endswith(b"0\r\n\r\n"):
                got += c.recv(65536)
        q = statistics.quantiles(delays, n=100)
        out["SSE first chunk"] = {"p50": q[49], "p99": q[98]}

        load = ("-z", "3s", "-c", "32")
        out["load, HTTP/1"] = oha(*load)
        out["load, HTTP/2"] = oha("--http2", "-z", "3s", "-c", "4", "-p", "16")
        oha(
            "-n",
            "2000",
            "-c",
            "32",
            *post,
            *shim,
            via=[],
            url=f"https://{APERTURE if which == 'direct' else API}/v1/messages",
        )
        out["32 MB downloads"] = oha("-n", "24", "-c", "4", url=f"https://{TAIL}/big")
        if which != "direct":
            out["peak"] = {n: lab.memory(n)["VmHWM"] for n in lab.pids}
            time.sleep(3)
            out["after load"] = {n: lab.memory(n)["VmRSS"] for n in lab.pids}
        lab.stop()
    print(json.dumps(out), flush=True)
    os._exit(0)


def main():
    repo, native = Path(sys.argv[1]).resolve(), sys.argv[2]
    names, res = ("direct", "mitmproxy", "native"), {}
    for n in names:
        cmd = ["unshare", "-Urnm", sys.executable, __file__, "--run", n, repo, native]
        r = subprocess.run(cmd, stdout=subprocess.PIPE, text=True, check=True)
        res[n] = json.loads(r.stdout.splitlines()[-1])
    cpu = next(
        (ln for ln in open("/proc/cpuinfo") if ln.startswith("model name")), ": ?"
    )
    print(
        f"{cpu.split(':')[1].strip()}, {os.cpu_count()} threads, {platform.release()}"
    )
    d, m, x = (res[n] for n in names)
    print(f"\n{'':44}{'direct':>10}{'mitmproxy':>12}{'native':>10}")
    for k in ("idle", "after load", "peak"):
        for n, what in (("tailnet", "tailnet-mitm"), ("shim", "claude shim")):
            row = f"{m[k][n] / 1024:>12.1f}{x[k][n] / 1024:>10.1f}"
            print(f"{f'RSS MiB, {k}, {what}':44}{'':>10}{row}")
    for k, v in d.items():
        for u in ("rps", "MB/s") if "load" in k else ("p50", "p99"):
            if u == ("rps" if "MB" in k else "MB/s"):
                continue
            a, b, c = v[u], m[k][u], x[k][u]
            print(
                f"{k + ', ' + (u if 'load' in k else u + ' ms'):44}{a:>10.2f}{b:>12.2f}{c:>10.2f}"
            )


if sys.argv[1] == "--run":
    sys.path.insert(0, str(Path(__file__).parent))
    run(sys.argv[2], Path(sys.argv[3]), sys.argv[4])
else:
    main()
