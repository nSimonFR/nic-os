#!/usr/bin/env python3
"""Print where the Steam Deck's Find My tag was last seen.

Reads the private key from a macless-haystack devices JSON, signs in to Apple
(once; the session is saved next to the key) and decrypts the location reports
iPhones uploaded for it. Apple keeps reports for about 7 days.

The anisette comes from Apple's macOS 26.7.1 `adid` (x86_64), run in an emulator.
Apple's binary is not redistributable, so it is not in the package: extract it once
from Apple's macOS 26.7.1 update and put it at ADID (or set MACOS_ADI_BINARY).
"""

from __future__ import annotations

import argparse
import getpass
import hashlib
import json
import os
import sys
import time
from pathlib import Path

CONFIG = Path.home() / ".config/findmy"
# Holds Apple session tokens, the emulated Mac's identity and the password: 0600 only.
ACCOUNT = CONFIG / "account.json"
ADID = Path(os.environ.get("MACOS_ADI_BINARY", CONFIG / "adid-26.7.1.x86_64"))
ADID_SHA256 = "4b6b320f08edcf5d65ed1141399b76a8d9323fee2045c577c5d2f30f35a5dae1"


def check_adid() -> None:
    if not ADID.is_file():
        sys.exit(
            f"Missing {ADID}: copy Apple's macOS 26.7.1 x86_64 adid there (see findmy-deck -h)."
        )
    if hashlib.sha256(ADID.read_bytes()).hexdigest() != ADID_SHA256:
        sys.exit(
            f"{ADID} is not the macOS 26.7.1 (25G241) x86_64 adid (SHA-256 mismatch)."
        )
    os.environ["MACOS_ADI_BINARY"] = str(ADID)


def load_keys(path: Path):
    from findmy import KeyPair

    devices = json.loads(path.read_text())
    if isinstance(devices, dict):
        devices = [devices]
    return [
        KeyPair.from_b64(b64)
        for device in devices
        for b64 in [device["privateKey"], *device.get("additionalKeys", [])]
    ]


def save(account) -> None:
    CONFIG.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(ACCOUNT, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(account.to_json(), f)


def login():
    from findmy import (
        AppleAccount,
        LocalAnisetteProvider,
        LoginState,
        SmsSecondFactorMethod,
    )

    account = AppleAccount(LocalAnisetteProvider())
    email = input("Apple ID email: ").strip().lower()
    password = getpass.getpass("Apple ID password: ")
    if account.login(email, password) == LoginState.REQUIRE_2FA:
        methods = account.get_2fa_methods()
        for i, method in enumerate(methods):
            if isinstance(method, SmsSecondFactorMethod):
                print(f"{i}: SMS to {method.phone_number}")
            else:
                print(f"{i}: code on a trusted Apple device")
        method = methods[int(input("Send the code with [0]: ") or 0)]
        method.request()
        method.submit(input("Code: ").strip())
    if account.login_state != LoginState.LOGGED_IN:
        sys.exit(f"Sign-in stopped at {account.login_state.name}.")
    save(account)
    return account


def serve(account, port: int, open_browser: bool) -> None:
    """macless-haystack's endpoint API on localhost, plus its web app at /macless-haystack/."""
    import base64
    import functools
    import http.server
    import webbrowser

    web = os.environ.get("FINDMY_DECK_WEB")

    class Handler(http.server.SimpleHTTPRequestHandler):
        def do_GET(self):
            if self.path in ("/", ""):
                self.send_response(302)
                self.send_header("Location", "/macless-haystack/")
                self.end_headers()
                return
            if not self.path.startswith("/macless-haystack/") or not web:
                self.send_error(404)
                return
            self.path = self.path.removeprefix("/macless-haystack")
            super().do_GET()

        def do_POST(self):
            body = json.loads(
                self.rfile.read(int(self.headers.get("content-length", 0)))
            )
            ids, days = list(body["ids"]), int(body.get("days", 7))
            try:
                raw = account._evt_loop.run_until_complete(  # noqa: SLF001
                    account._asyncacc.fetch_raw_reports([(ids, [])])  # noqa: SLF001
                )
                save(account)
            except Exception as e:  # noqa: BLE001
                self.send_error(502, str(e))
                return
            # Payload bytes 0-3: seconds since 2001-01-01 (Apple epoch).
            cutoff = time.time() - days * 86400
            results = []
            for r in raw:
                ts = int.from_bytes(r.payload[0:4], "big") + 978307200
                if ts > cutoff:
                    results.append(
                        {
                            "id": base64.b64encode(r.hashed_adv_key_bytes).decode(),
                            "payload": base64.b64encode(r.payload).decode(),
                            "datePublished": ts * 1000,
                            "statusCode": 0,
                        }
                    )
            results.sort(key=lambda x: x["datePublished"], reverse=True)
            out = json.dumps({"statusCode": "200", "results": results}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)

        def log_message(self, fmt, *a):
            pass

    handler = functools.partial(Handler, directory=web) if web else Handler
    httpd = http.server.HTTPServer(("127.0.0.1", port), handler)
    url = f"http://localhost:{port}/macless-haystack/"
    print(
        f"Serving on {url} (Ctrl-C to stop). Import {CONFIG / 'steamdeck_devices.json'} once."
    )
    if open_browser:
        webbrowser.open(url)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__.splitlines()[0],
        epilog=f"adid: {ADID}, SHA-256 {ADID_SHA256}.",
    )
    parser.add_argument(
        "--devices",
        type=Path,
        default=CONFIG / "steamdeck_devices.json",
        help="macless-haystack devices JSON (default: %(default)s)",
    )
    parser.add_argument(
        "-n", type=int, default=5, help="reports to show, newest first (default: 5)"
    )
    parser.add_argument(
        "--relogin",
        action="store_true",
        help="drop the saved session and sign in again",
    )
    parser.add_argument(
        "--serve",
        nargs="?",
        const=6176,
        type=int,
        metavar="PORT",
        help="serve the macless-haystack map app on localhost (default port 6176)",
    )
    parser.add_argument(
        "--no-open", action="store_true", help="with --serve: do not open the browser"
    )
    args = parser.parse_args()

    check_adid()
    from findmy import AppleAccount

    keys = load_keys(args.devices)
    if args.relogin or not ACCOUNT.exists():
        account = login()
    else:
        account = AppleAccount.from_json(ACCOUNT)
    if args.serve:
        serve(account, args.serve, not args.no_open)
        return 0
    try:
        history = account.fetch_location_history(keys)
    finally:
        save(account)

    reports = sorted(
        (r for rs in history.values() for r in rs),
        key=lambda r: r.timestamp,
        reverse=True,
    )
    if not reports:
        print(
            "No reports in the last 7 days: the Deck was off, asleep, or no iPhone passed by."
        )
        return 1
    for r in reports[: args.n]:
        print(
            f"{r.timestamp:%Y-%m-%d %H:%M}  {r.latitude:.6f},{r.longitude:.6f}  ±{r.horizontal_accuracy} m"
            f"  https://maps.apple.com/?q=Steam%20Deck&ll={r.latitude},{r.longitude}"
        )
    print(f"{len(reports)} reports in total.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
