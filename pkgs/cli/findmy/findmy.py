#!/usr/bin/env python3
"""findmy: locate your own OpenHaystack-style Find My tags.

Every device is a macless-haystack devices file in ~/.config/findmy/<name>_devices.json
(private key included, keep it 0600). Apple stores the location reports that iPhones
upload for about 7 days; this signs in to Apple once and decrypts them locally.

The anisette comes from Apple's macOS 26.7.1 `adid` (x86_64), run in an emulator.
Apple's binary is not redistributable, so it is not packaged: extract it once from
Apple's macOS 26.7.1 update and put it at ~/.config/findmy/adid-26.7.1.x86_64.
"""

from __future__ import annotations

import argparse
import base64
import getpass
import hashlib
import json
import os
import sys
import threading
import time
from datetime import datetime
from pathlib import Path

CONFIG = Path.home() / ".config/findmy"
# Apple session tokens, the emulated Mac's identity and the password: 0600 only.
ACCOUNT = CONFIG / "account.json"
ADID = Path(os.environ.get("MACOS_ADI_BINARY", CONFIG / "adid-26.7.1.x86_64"))
ADID_SHA256 = "4b6b320f08edcf5d65ed1141399b76a8d9323fee2045c577c5d2f30f35a5dae1"
APPLE_EPOCH = 978307200  # 2001-01-01, the base of report timestamps


def die(msg: str) -> None:
    sys.exit(f"findmy: {msg}")


def check_adid() -> None:
    if not ADID.is_file():
        die(
            f"missing {ADID}: copy Apple's macOS 26.7.1 x86_64 adid there (SHA-256 {ADID_SHA256})."
        )
    if hashlib.sha256(ADID.read_bytes()).hexdigest() != ADID_SHA256:
        die(f"{ADID} is not the macOS 26.7.1 (25G241) x86_64 adid (SHA-256 mismatch).")
    os.environ["MACOS_ADI_BINARY"] = str(ADID)


def write_private(path: Path, text: str) -> None:
    CONFIG.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)


def load_devices(only: str | None = None) -> dict[str, list]:
    """{device name: [KeyPair, ...]} from every <name>_devices.json."""
    from findmy import KeyPair

    devices: dict[str, list] = {}
    for path in sorted(CONFIG.glob("*_devices.json")):
        entries = json.loads(path.read_text())
        for dev in entries if isinstance(entries, list) else [entries]:
            name = dev.get("name") or path.name.removesuffix("_devices.json")
            if only and name != only:
                continue
            keys = [dev["privateKey"], *dev.get("additionalKeys", [])]
            devices.setdefault(name, []).extend(KeyPair.from_b64(k) for k in keys)
    if not devices:
        die(
            f"no device {only!r}"
            if only
            else f"no devices: add one with `findmy new NAME` ({CONFIG}/*_devices.json)"
        )
    return devices


def save(account) -> None:
    write_private(ACCOUNT, json.dumps(account.to_json()))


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
            label = (
                f"SMS to {method.phone_number}"
                if isinstance(method, SmsSecondFactorMethod)
                else "code on a trusted Apple device"
            )
            print(f"  {i}: {label}")
        method = methods[int(input("Send the code with [0]: ") or 0)]
        method.request()
        method.submit(input("Code: ").strip())
    if account.login_state != LoginState.LOGGED_IN:
        die(f"sign-in stopped at {account.login_state.name}.")
    save(account)
    print("Signed in.")
    return account


def account(interactive: bool = True):
    from findmy import AppleAccount

    check_adid()
    if not ACCOUNT.exists():
        if not interactive:
            die("not signed in to Apple: run `findmy login` first.")
        print("Not signed in to Apple yet.")
        return login()
    return AppleAccount.from_json(ACCOUNT)


def ago(ts: datetime) -> str:
    s = int(time.time() - ts.timestamp())
    for unit, n in (("d", 86400), ("h", 3600), ("min", 60)):
        if s >= n:
            return f"{s // n} {unit} ago"
    return "just now"


def cmd_where(args) -> int:
    devices = load_devices(args.device)
    acc = account()
    try:
        history = acc.fetch_location_history(
            [k for keys in devices.values() for k in keys]
        )
    finally:
        save(acc)
    by_key = {
        k.hashed_adv_key_bytes: name for name, keys in devices.items() for k in keys
    }
    reports: dict[str, list] = {name: [] for name in devices}
    for key, rs in history.items():
        reports[by_key[key.hashed_adv_key_bytes]].extend(rs)
    for name, rs in reports.items():
        # Several iPhones often upload the same fix.
        reports[name] = list(
            {(r.timestamp, r.latitude, r.longitude): r for r in rs}.values()
        )
    width = max(map(len, devices))
    missing = 0
    for name, rs in reports.items():
        rs.sort(key=lambda r: r.timestamp, reverse=True)
        if not rs:
            print(
                f"{name:<{width}}  no report in 7 days (off, asleep, or no iPhone nearby)"
            )
            missing += 1
            continue
        for i, r in enumerate(rs[: args.n]):
            label = name if i == 0 else ""
            print(
                f"{label:<{width}}  {r.timestamp:%a %d %b %H:%M} ({ago(r.timestamp)})  ±{r.horizontal_accuracy} m"
                f"  https://maps.apple.com/?q={name}&ll={r.latitude:.6f},{r.longitude:.6f}"
            )
    return 1 if missing == len(reports) else 0


def cmd_login(_args) -> int:
    check_adid()
    login()
    return 0


def cmd_new(args) -> int:
    from findmy import KeyPair

    name = args.name
    devices_file = CONFIG / f"{name}_devices.json"
    if devices_file.exists():
        die(f"{devices_file} already exists")
    key = KeyPair.new()
    device = {
        "id": int.from_bytes(os.urandom(3), "big"),
        "colorComponents": [0, 1, 0, 1],
        "name": name,
        "privateKey": key.private_key_b64,
        "icon": "",
        "isActive": True,
        "additionalKeys": [],
    }
    write_private(devices_file, json.dumps([device]))
    write_private(
        CONFIG / f"{name}.keys",
        f"Private key: {key.private_key_b64}\nAdvertisement key: {key.adv_key_b64}\nHashed adv key: {key.hashed_adv_key_b64}\n",
    )
    print(f"Created {devices_file} (back it up: it holds the private key).")
    print(f"Advertisement key, for the device's broadcaster:\n{key.adv_key_b64}")
    return 0


def cmd_map(args) -> int:
    """macless-haystack's web app plus its endpoint API on localhost, backed by our session."""
    import functools
    import http.server
    import webbrowser

    check_adid()
    if not ACCOUNT.exists():
        die("not signed in to Apple: run `findmy login` first.")
    lock = threading.Lock()
    web = os.environ.get("FINDMY_WEB")
    # Serve the page at once; FindMy.py takes 8-90 s to import on a busy Pi, so it
    # loads in the background and the first fetch waits for it.
    ready = threading.Event()
    state: dict = {}

    def warm() -> None:
        try:
            state["acc"] = account(interactive=False)
        except BaseException as e:  # noqa: BLE001 - die() raises SystemExit
            state["err"] = str(e)
            print(
                f"findmy: cannot load the Apple session: {e}",
                file=sys.stderr,
                flush=True,
            )
        finally:
            ready.set()

    threading.Thread(target=warm, daemon=True).start()

    class Handler(http.server.SimpleHTTPRequestHandler):
        def do_GET(self):
            if self.path in ("/", ""):
                self.send_response(302)
                self.send_header("Location", "/macless-haystack/")
                self.end_headers()
            elif web and self.path.startswith("/macless-haystack/"):
                self.path = self.path.removeprefix("/macless-haystack")
                super().do_GET()
            else:
                self.send_error(404)

        def do_POST(self):
            try:
                body = json.loads(
                    self.rfile.read(int(self.headers.get("content-length", 0)))
                )
                ids, days = [str(i) for i in body["ids"]], int(body.get("days", 7))
            except (ValueError, KeyError, TypeError):
                self.send_error(400, "expected {ids, days}")
                return
            if not ready.wait(300) or "err" in state:
                self.send_error(503, state.get("err", "still loading, try again"))
                return
            acc = state["acc"]
            try:
                with lock:
                    raw = acc._evt_loop.run_until_complete(
                        acc._asyncacc.fetch_raw_reports([([i], []) for i in ids])
                    )  # noqa: SLF001
                    save(acc)
            except Exception as e:  # noqa: BLE001
                print(f"fetch failed: {e}", file=sys.stderr)
                self.send_error(502, f"Apple fetch failed: {e}")
                return
            cutoff = time.time() - days * 86400
            results = [
                {
                    "id": base64.b64encode(r.hashed_adv_key_bytes).decode(),
                    "payload": base64.b64encode(r.payload).decode(),
                    "datePublished": ts * 1000,
                    "statusCode": 0,
                }
                for r in raw
                if (ts := int.from_bytes(r.payload[0:4], "big") + APPLE_EPOCH) > cutoff
            ]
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
    try:
        httpd = http.server.ThreadingHTTPServer((args.bind, args.port), handler)
    except OSError as e:
        die(
            f"cannot listen on {args.bind}:{args.port}: {e.strerror} (already running?)"
        )
    url = f"http://localhost:{args.port}/macless-haystack/"
    print(f"Map on {url}  (Ctrl-C to stop)", flush=True)
    print(
        f"First time: + > Import from JSON File > {CONFIG}/<name>_devices.json",
        flush=True,
    )
    if not args.no_open:
        webbrowser.open(url)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print()
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(prog="findmy", description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd")

    p = sub.add_parser("where", help="last known positions (default)")
    p.add_argument("device", nargs="?", help="only this device")
    p.add_argument("-n", type=int, default=1, help="reports per device (default: 1)")
    p.set_defaults(func=cmd_where)

    p = sub.add_parser("map", help="open the map app in the browser")
    p.add_argument(
        "--port",
        type=int,
        default=6176,
        help="default: 6176 (the app's default endpoint)",
    )
    p.add_argument("--bind", default="127.0.0.1", help="default: 127.0.0.1")
    p.add_argument("--no-open", action="store_true", help="do not open the browser")
    p.set_defaults(func=cmd_map)

    p = sub.add_parser("login", help="sign in to Apple again")
    p.set_defaults(func=cmd_login)

    p = sub.add_parser("new", help="create keys for a new device")
    p.add_argument("name")
    p.set_defaults(func=cmd_new)

    argv = sys.argv[1:]
    if not argv or (argv[0] not in sub.choices and argv[0] not in ("-h", "--help")):
        argv = ["where", *argv]
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
