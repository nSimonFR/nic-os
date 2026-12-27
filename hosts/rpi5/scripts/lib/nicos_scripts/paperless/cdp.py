"""A real Chromium driven over the DevTools protocol, for portals whose login
refuses plain HTTP and headless browsers."""

import base64
import json
import os
import shlex
import signal
import socket
import subprocess
import time
import urllib.parse
import urllib.request
from pathlib import Path

FETCH_TIMEOUT = 60  # seconds per document request


class BrowserError(Exception):
    pass


class Tab:
    """The first page of a Chromium (whose URL contains `match`), over the
    DevTools websocket."""

    def __init__(self, port, connect=None, tries=60, match=""):
        import websocket

        for _ in range(tries):
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/json") as r:
                    pages = [
                        t
                        for t in json.load(r)
                        if t["type"] == "page" and match in t["url"]
                    ]
                if pages:
                    break
            except OSError:
                pass
            time.sleep(0.5)
        else:
            raise BrowserError("Chromium's DevTools never answered")
        url = pages[0]["webSocketDebuggerUrl"]
        self.ws = (connect or websocket.create_connection)(url, timeout=120)
        self.n = 0

    def call(self, method, **params):
        self.n += 1
        self.ws.send(json.dumps({"id": self.n, "method": method, "params": params}))
        while True:
            reply = json.loads(self.ws.recv())
            if reply.get("id") == self.n:
                if "error" in reply:
                    raise BrowserError(f"{method}: {reply['error'].get('message')}")
                return reply.get("result", {})

    def js(self, expression):
        result = self.call(
            "Runtime.evaluate",
            expression=expression,
            returnByValue=True,
            awaitPromise=True,
        )
        if "exceptionDetails" in result:
            details = result["exceptionDetails"]
            what = details.get("exception", {}).get("description") or details.get(
                "text"
            )
            raise BrowserError(f"page script failed: {str(what)[:200]}")
        return result.get("result", {}).get("value")

    def go(self, url, settle=8):
        self.call("Page.navigate", url=url)
        time.sleep(settle)

    def wait(self, expression, timeout=60, settle=3):
        """The expression's first truthy value that still holds `settle`
        seconds later (redirect chains flash intermediate pages)."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = self.js(expression)
            if value:
                time.sleep(settle)
                if self.js(expression) == value:
                    return value
            time.sleep(1)
        return None


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Browser:
    """Chromium started by `command` (under xvfb-run) with its own profile."""

    def __init__(self, command, profile):
        # Chromium falls back to ~/.config/chromium when it cannot create the
        # profile dir: fail here instead.
        Path(profile).mkdir(parents=True, exist_ok=True)
        self.port = free_port()
        args = shlex.split(command) + [
            "--no-first-run",
            "--no-default-browser-check",
            "--password-store=basic",
            "--window-size=1366,900",
            f"--user-data-dir={profile}",
            f"--remote-debugging-port={self.port}",
            "about:blank",
        ]
        # Own process group: xvfb-run, Xvfb and every Chromium child go together.
        self.proc = subprocess.Popen(
            args,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )

    def tab(self):
        return Tab(self.port)

    def close(self):
        try:
            os.killpg(self.proc.pid, signal.SIGTERM)
            self.proc.wait(timeout=20)
        except (ProcessLookupError, subprocess.TimeoutExpired):
            try:
                os.killpg(self.proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


def fetch_js(url, form=None):
    """A same-origin fetch in the page (its cookies), the body in base64."""
    body = ""
    if form is not None:
        body = (
            "const f = document.querySelector('form[action*=attestation]');"
            "const fd = new FormData();"
            "fd.append('attestation[_token]', f.querySelector('[name=\"attestation[_token]\"]').value);"
            f"const p = {json.dumps(form)}; for (const k in p) fd.append(k, p[k]);"
        )
    post = "method: 'POST', body: fd, " if form is not None else ""
    # A hung request answers status 0 after FETCH_TIMEOUT, before the
    # websocket's own timeout would kill the whole run.
    return f"""(async () => {{ {body}
      try {{
        const res = await fetch({json.dumps(url)}, {{{post}credentials: 'include',
          signal: AbortSignal.timeout({FETCH_TIMEOUT * 1000})}});
        const b = new Uint8Array(await res.arrayBuffer());
        let s = ''; for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000));
        return JSON.stringify({{status: res.status, b64: btoa(s)}});
      }} catch (e) {{ return JSON.stringify({{status: 0, b64: ''}}); }} }})()"""


def pdf_of(tab, url, form=None, tries=2):
    """The PDF at `url`, or None when there is no document for that period
    (a 500, HTML). No answer twice fails the run, so the retry asks again."""
    for _ in range(tries):
        reply = json.loads(tab.js(fetch_js(url, form)))
        if reply["status"]:
            data = base64.b64decode(reply["b64"])
            return data if reply["status"] == 200 and data[:4] == b"%PDF" else None
    raise BrowserError(f"no answer from {urllib.parse.urlparse(url).path}")
