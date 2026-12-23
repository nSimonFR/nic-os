"""Serves the T3 Code web app to this Deck only. Usage: serve.py <folder> <port>. Stops with its parent."""

import ctypes
import os
import signal
import sys
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

ctypes.CDLL(None).prctl(1, signal.SIGTERM)  # PR_SET_PDEATHSIG


class App(SimpleHTTPRequestHandler):
    extensions_map = {
        **SimpleHTTPRequestHandler.extensions_map,
        ".js": "text/javascript",
        ".mjs": "text/javascript",
        ".wasm": "application/wasm",
        ".webmanifest": "application/manifest+json",
    }

    def send_head(self):
        path = self.path.split("?")[0]
        # Its routes (/pair, /settings…) are not files: the app itself reads them.
        if not path.startswith("/assets/") and not os.path.isfile(
            self.translate_path(path)
        ):
            self.path = "/index.html"
        return super().send_head()

    def end_headers(self):
        fixed = self.path.startswith("/assets/")
        self.send_header(
            "Cache-Control", "max-age=31536000, immutable" if fixed else "no-cache"
        )
        super().end_headers()

    def log_message(self, *args):
        pass


folder, port = sys.argv[1], int(sys.argv[2])
ThreadingHTTPServer(
    ("127.0.0.1", port), lambda *a: App(*a, directory=folder)
).serve_forever()
