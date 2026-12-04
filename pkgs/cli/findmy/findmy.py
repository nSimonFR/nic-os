#!/usr/bin/env python3
"""findmy: locate your own OpenHaystack-style Find My tags and Apple accessories.

Every device is a macless-haystack devices file in ~/.config/findmy/<name>_devices.json
(private key included, keep it 0600). Apple stores the location reports that iPhones
upload for about 7 days; this signs in to Apple once and decrypts them locally.

Apple accessories (AirTags, UGREEN/Chipolo trackers, AirPods, iDevices) roll their key
every 15 min, so they can't be a static devices file. Their master secret lives in a
serialised FindMyAccessory file at ~/.config/findmy/accessories/<id>.json (0600),
decrypted once from a paired Mac's Find My store. `where` reads them directly;
`export` expands a time window of their rolling keys into a macless-haystack import
file, so the map (in the browser) and the Pi relay never hold the master secret.

iPhones, Macs and AirPods also report their own position to iCloud, which is what
icloud.com/find shows. `icloud-login` signs in to that service (2FA once; the
session lives in ~/.config/findmy/icloud/), and `icloud-link` gives each device a
virtual tag: the map server seals the iCloud position into a report for the tag's
public key, so the same map app shows it, and only the browser holds the private key.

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
import struct
import sys
import threading
import time
from datetime import datetime
from pathlib import Path

CONFIG = Path.home() / ".config/findmy"
# Master secrets of paired Apple accessories (FindMyAccessory JSON), one per file.
ACCESSORIES = CONFIG / "accessories"
# Apple session tokens, the emulated Mac's identity and the password: 0600 only.
ACCOUNT = CONFIG / "account.json"
ADID = Path(os.environ.get("MACOS_ADI_BINARY", CONFIG / "adid-26.7.1.x86_64"))
ADID_SHA256 = "4b6b320f08edcf5d65ed1141399b76a8d9323fee2045c577c5d2f30f35a5dae1"
APPLE_EPOCH = 978307200  # 2001-01-01, the base of report timestamps
# iCloud web session (pyicloud cookies), 0700; and the virtual tags it feeds:
# {hashed key-id: {"device": iCloud device id, "name", "adv": public key}}, public only.
ICLOUD = CONFIG / "icloud"
ICLOUD_TAGS = CONFIG / "icloud_tags.json"
# Where `push` sends the latest fixes: {"urls": [OwnTracks HTTP endpoints], "names":
# {device: display name}}, 0600 (a Home Assistant webhook or a Dawarich API key is the
# credential). Devices sharing a display name merge into one, newest fix first.
OWNTRACKS = CONFIG / "owntracks.json"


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


def load_devices(only: str | None = None, *, required: bool = True) -> dict[str, list]:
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
    if required and not devices:
        die(
            f"no device {only!r}"
            if only
            else f"no devices: add one with `findmy new NAME` ({CONFIG}/*_devices.json)"
        )
    return devices


def accessory_name(blob: dict) -> str:
    """Display name for a stored accessory: its emoji + name, else its identifier."""
    name = blob.get("name") or (blob.get("identifier") or "accessory")[:8]
    emoji = blob.get("emoji") or ""
    return f"{emoji} {name}".strip()


def load_accessories(only: str | None = None) -> dict[str, object]:
    """{name: FindMyAccessory} from every accessories/<id>.json (empty if none)."""
    from findmy import FindMyAccessory

    out: dict[str, object] = {}
    if not ACCESSORIES.is_dir():
        return out
    for path in sorted(ACCESSORIES.glob("*.json")):
        blob = json.loads(path.read_text())
        name = accessory_name(blob)
        ident = blob.get("identifier") or ""
        if (
            only
            and only not in (name, blob.get("name"), ident)
            and not ident.startswith(only)
        ):
            continue
        out[name] = FindMyAccessory.from_json(blob["accessory"])
    return out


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


def apple_credentials() -> tuple[str, str | None]:
    """Apple ID and password: from the FindMy.py session if there, else asked."""
    try:
        acct = json.loads(ACCOUNT.read_text())["account"]
        return acct["username"], acct.get("password")
    except (OSError, ValueError, KeyError, TypeError):
        return input("Apple ID email: ").strip().lower(), None


def icloud(interactive: bool = False):
    """A signed-in pyicloud session; 2FA only when `interactive` (icloud-login)."""
    from pyicloud import PyiCloudService

    ICLOUD.mkdir(mode=0o700, parents=True, exist_ok=True)
    user, password = apple_credentials()
    if password is None:
        if not interactive:
            die("no Apple password on file: run `findmy icloud-login`.")
        password = getpass.getpass("Apple ID password: ")
    api = PyiCloudService(user, password, cookie_directory=str(ICLOUD))
    if api.requires_2fa or api.requires_2sa:
        if not interactive:
            die("the iCloud session expired: run `findmy icloud-login`.")
        api.request_2fa_code()
        where = (
            "by SMS"
            if api.two_factor_delivery_method == "sms"
            else "on your Apple devices"
        )
        if not api.validate_2fa_code(input(f"Code sent {where}: ").strip()):
            die("Apple refused the code.")
        if not api.is_trusted_session:
            api.trust_session()
    return api


def icloud_positions(api, locate: bool) -> dict[str, dict]:
    """{iCloud device id: {name, lat, lon, accuracy, ts}} for devices with a fix."""
    devices = api.devices
    if locate:
        # Asks every online device for a fresh fix, like opening icloud.com/find.
        devices.refresh(locate=True)
    out = {}
    for d in devices:
        loc = d.location or {}
        if loc.get("latitude") is None:
            continue
        out[d.data["id"]] = {
            "name": d.name,
            "lat": loc["latitude"],
            "lon": loc["longitude"],
            "accuracy": loc.get("horizontalAccuracy") or 0,
            "ts": int(loc.get("timeStamp", time.time() * 1000)) // 1000,
        }
    return out


def seal_report(
    adv_b64: str, lat: float, lon: float, accuracy: float, ts: int
) -> bytes:
    """A Find My location report for a public key, as Apple serves them (88 bytes).

    Same layout and ECIES as an iPhone's report: timestamp, confidence, ephemeral
    P-224 key, AES-GCM(lat, lon, accuracy, status) with an X9.63 SHA-256 KDF. Only
    the holder of the tag's private key (the browser) can open it.
    """
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

    # The advertised key is the point's x only; either y gives the same ECDH x.
    pub = ec.EllipticCurvePublicKey.from_encoded_point(
        ec.SECP224R1(), b"\x02" + base64.b64decode(adv_b64)
    )
    eph = ec.generate_private_key(ec.SECP224R1())
    eph_pub = eph.public_key().public_bytes(
        serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint
    )
    shared = eph.exchange(ec.ECDH(), pub)
    key = hashlib.sha256(shared + b"\x00\x00\x00\x01" + eph_pub).digest()
    enc = Cipher(algorithms.AES(key[:16]), modes.GCM(key[16:])).encryptor()
    plain = struct.pack(
        ">iiBB", round(lat * 1e7), round(lon * 1e7), min(255, int(accuracy)), 0
    )
    sealed = enc.update(plain) + enc.finalize()
    return (ts - APPLE_EPOCH).to_bytes(4, "big") + b"\x03" + eph_pub + sealed + enc.tag


def ago(ts: datetime) -> str:
    s = int(time.time() - ts.timestamp())
    for unit, n in (("d", 86400), ("h", 3600), ("min", 60)):
        if s >= n:
            return f"{s // n} {unit} ago"
    return "just now"


def cmd_where(args) -> int:
    devices = load_devices(args.device, required=False)
    accessories = load_accessories(args.device)
    if not devices and not accessories:
        die(
            f"no device or accessory {args.device!r}"
            if args.device
            else f"nothing to locate: add a tag with `findmy new NAME`, or an "
            f"accessory file in {ACCESSORIES}/"
        )
    # One flat query list; the history is keyed by the very object we pass in
    # (a KeyPair for a tag, the FindMyAccessory itself for an accessory).
    sources: list[tuple[str, object]] = [
        (name, k) for name, keys in devices.items() for k in keys
    ]
    sources += [(name, a) for name, a in accessories.items()]
    acc = account()
    try:
        history = acc.fetch_location_history([src for _, src in sources])
    finally:
        save(acc)
    reports: dict[str, list] = {name: [] for name, _ in sources}
    for name, src in sources:
        reports[name].extend(history.get(src, []))
    for name, rs in reports.items():
        # Several iPhones often upload the same fix.
        reports[name] = list(
            {(r.timestamp, r.latitude, r.longitude): r for r in rs}.values()
        )
    width = max(map(len, reports))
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
    if ICLOUD.is_dir() and not args.device:
        try:
            for pos in icloud_positions(icloud(), locate=False).values():
                ts = datetime.fromtimestamp(pos["ts"])
                print(
                    f"{pos['name']} (iCloud)  {ts:%a %d %b %H:%M} ({ago(ts)})  ±{int(pos['accuracy'])} m"
                    f"  https://maps.apple.com/?q={pos['name']}&ll={pos['lat']:.6f},{pos['lon']:.6f}"
                )
        except SystemExit as e:
            print(e, file=sys.stderr)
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


def cmd_export(args) -> int:
    """Expand accessories' rolling keys over a time window into a map-import file."""
    from datetime import timedelta, timezone

    accessories = load_accessories(args.name)
    if not accessories:
        die(
            f"no accessory {args.name!r}"
            if args.name
            else f"no accessory files in {ACCESSORIES}/"
        )
    now = datetime.now(timezone.utc)
    start, end = now - timedelta(days=args.back), now + timedelta(days=args.forward)
    out = []
    for i, (name, acc_obj) in enumerate(accessories.items(), 1):
        # keys_between clamps its lower bound to the pairing index, so for a device
        # paired long ago it returns every key since pairing (100k+). Bound the index
        # range by hand with get_max_index at both ends for a true sliding window.
        lo = max(0, acc_obj.get_max_index(start))
        hi = acc_obj.get_max_index(end)
        seen: dict[str, None] = {}
        for ind in range(lo, hi + 1):
            for k in acc_obj.keys_at(ind):
                seen.setdefault(k.private_key_b64)
        privs = list(seen)
        out.append(
            {
                "id": i,
                "colorComponents": [0, 1, 0, 1],
                "name": name,
                "privateKey": privs[0],
                "additionalKeys": privs[1:],
                "icon": "mappin",
                "isActive": True,
            }
        )
        print(f"  {name}: {len(privs)} keys", file=sys.stderr)
    dest = (
        Path(args.out).expanduser() if args.out else CONFIG / "accessories_import.json"
    )
    write_private(dest, json.dumps(out))
    print(f"Wrote {dest} ({start:%d %b}–{end:%d %b}).")
    print(f"Import it into the map once: + > Import from JSON File > {dest}")
    print("Re-run and re-import before the window ends to keep the map current.")
    return 0


def cmd_icloud_login(_args) -> int:
    api = icloud(interactive=True)
    names = ", ".join(d.name for d in api.devices)
    print(f"Signed in to iCloud. Devices: {names or 'none'}.")
    print("Next: `findmy icloud-link` to put them on the map.")
    return 0


def cmd_icloud_link(args) -> int:
    """Give each iCloud device a virtual tag; write the browser's import file."""
    from findmy import KeyPair

    tags = json.loads(ICLOUD_TAGS.read_text()) if ICLOUD_TAGS.exists() else {}
    if args.reset:
        tags = {}
    linked = {t["device"] for t in tags.values()}
    out = []
    for d in icloud().devices:
        if d.data["id"] in linked:
            print(f"  {d.name}: already linked (--reset to relink all)")
            continue
        key = KeyPair.new()
        tags[key.hashed_adv_key_b64] = {
            "device": d.data["id"],
            "name": d.name,
            "adv": key.adv_key_b64,
        }
        out.append(
            {
                "id": int.from_bytes(os.urandom(3), "big"),
                "colorComponents": [0, 0.5, 1, 1],
                "name": f"{d.name} (iCloud)",
                "privateKey": key.private_key_b64,
                "additionalKeys": [],
                "icon": "mappin",
                "isActive": True,
            }
        )
        print(f"  {d.name}: linked")
    write_private(ICLOUD_TAGS, json.dumps(tags, indent=1))
    if not out:
        print("Nothing new to import.")
        return 0
    dest = Path(args.out).expanduser() if args.out else CONFIG / "icloud_import.json"
    write_private(dest, json.dumps(out))
    print(f"Wrote {dest}: + > Import from JSON File in the map, then delete it.")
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
    icloud_lock = threading.Lock()
    icloud_state: dict = {}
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

    def icloud_results(virtual: list[str], tags: dict) -> list[dict]:
        """Sealed reports for the virtual tags, from iCloud (fresh fix ≤ once a minute)."""
        if not virtual:
            return []
        with icloud_lock:
            now = time.time()
            # A failed sign-in waits an hour: each retry pops a 2FA prompt on Nico's devices.
            if now < icloud_state.get("retry_at", 0):
                return []
            try:
                if "api" not in icloud_state:
                    icloud_state["api"] = icloud()
                if now - icloud_state.get("at", 0) > 60:
                    icloud_state["pos"] = icloud_positions(
                        icloud_state["api"], locate=True
                    )
                    icloud_state["at"] = now
            except BaseException as e:  # noqa: BLE001 - die() raises SystemExit
                print(f"findmy: iCloud: {e}", file=sys.stderr, flush=True)
                icloud_state.clear()
                icloud_state["retry_at"] = now + 3600
                return []
        out = []
        for tid in virtual:
            pos = icloud_state["pos"].get(tags[tid]["device"])
            if pos:
                payload = seal_report(
                    tags[tid]["adv"], pos["lat"], pos["lon"], pos["accuracy"], pos["ts"]
                )
                out.append(
                    {
                        "id": tid,
                        "payload": base64.b64encode(payload).decode(),
                        "datePublished": pos["ts"] * 1000,
                        "statusCode": 0,
                    }
                )
        return out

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
            tags = json.loads(ICLOUD_TAGS.read_text()) if ICLOUD_TAGS.exists() else {}
            virtual = [i for i in ids if i in tags]
            ids = [i for i in ids if i not in tags]
            # Apple rejects a fetch of more than ~290 key-ids with an empty 200,
            # so an accessory's week of rolling keys (hundreds) came back blank.
            # Chunk the ids to stay under the cap; the Pi stays a pure relay.
            try:
                with lock:
                    raw = []
                    for j in range(0, len(ids), 250):
                        raw += acc._evt_loop.run_until_complete(
                            acc._asyncacc.fetch_raw_reports(
                                [([i], []) for i in ids[j : j + 250]]
                            )
                        )  # noqa: SLF001
                    save(acc)
            except Exception as e:  # noqa: BLE001
                print(f"fetch failed: {e}", file=sys.stderr)
                self.send_error(502, f"Apple fetch failed: {e}")
                return
            cutoff = time.time() - days * 86400
            results = icloud_results(virtual, tags)
            results += [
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
        f"First time: + > Import from JSON File > {CONFIG}/<name>_devices.json"
        f" (accessories: run `findmy export` first, then import its file)",
        flush=True,
    )
    if not args.no_open:
        webbrowser.open(url)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print()
    return 0


def cmd_push(args) -> int:
    """Send each device's latest fix to OwnTracks HTTP endpoints (Home Assistant, Dawarich).

    Covers the tags and accessories whose keys are on this machine, and the iCloud
    devices linked with `icloud-link`. One OwnTracks location per device, with the
    display name as the OwnTracks user: HA names its device_tracker after it.
    """
    import re
    import urllib.request

    try:
        conf = json.loads(OWNTRACKS.read_text())
        urls, names = conf["urls"], conf.get("names", {})
    except (OSError, ValueError, KeyError) as e:
        die(f'{OWNTRACKS}: expected {{"urls": [...]}} ({e})')
    fixes: dict[str, dict] = {}
    devices = load_devices(required=False)
    accessories = load_accessories()
    if devices or accessories:
        check_adid()
        sources = [(n, k) for n, keys in devices.items() for k in keys]
        sources += list(accessories.items())
        acc = account(interactive=False)
        try:
            history = acc.fetch_location_history([src for _, src in sources])
        finally:
            save(acc)
        for name, src in sources:
            for r in history.get(src, []):
                ts = int(r.timestamp.timestamp())
                if ts > fixes.get(name, {}).get("ts", 0):
                    fixes[name] = {
                        "lat": r.latitude,
                        "lon": r.longitude,
                        "accuracy": r.horizontal_accuracy,
                        "ts": ts,
                    }
    tags = json.loads(ICLOUD_TAGS.read_text()) if ICLOUD_TAGS.exists() else {}
    # A failed sign-in waits an hour: each retry pops a 2FA prompt on Nico's devices.
    stamp = CONFIG / "icloud_failed"
    if tags and not (stamp.exists() and time.time() - stamp.stat().st_mtime < 3600):
        try:
            positions = icloud_positions(icloud(), locate=True)
            stamp.unlink(missing_ok=True)
        except BaseException as e:  # noqa: BLE001 - die() raises SystemExit
            print(f"findmy: iCloud: {e}", file=sys.stderr)
            stamp.touch()
            positions = {}
        for tag in tags.values():
            if pos := positions.get(tag["device"]):
                fixes[pos["name"]] = pos
    merged: dict[str, dict] = {}
    for name, fix in fixes.items():
        name = names.get(name, name)
        if fix["ts"] > merged.get(name, {}).get("ts", 0):
            merged[name] = fix
    fixes = merged
    failed = 0
    for name, fix in sorted(fixes.items()):
        slug = re.sub(r"[^a-z0-9]+", "_", name.lower()).strip("_") or "device"
        msg = {
            "_type": "location",
            "lat": fix["lat"],
            "lon": fix["lon"],
            "acc": round(fix["accuracy"]),
            "tst": fix["ts"],
            "tid": slug[:2],
            # HA: device_tracker.<slug>_findmy, named after the user part.
            "topic": f"owntracks/{name.replace('/', '-')}/findmy",
        }
        for url in urls:
            req = urllib.request.Request(
                url,
                data=json.dumps(msg).encode(),
                headers={"Content-Type": "application/json"},
            )
            try:
                urllib.request.urlopen(req, timeout=30).close()
            except OSError as e:
                print(f"findmy: {name} -> {url.split('?')[0]}: {e}", file=sys.stderr)
                failed += 1
        print(
            f"{name}: {datetime.fromtimestamp(fix['ts']):%a %d %b %H:%M} ±{round(fix['accuracy'])} m"
        )
    if not fixes:
        print("findmy: no position to send", file=sys.stderr)
    return 1 if failed or not fixes else 0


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

    p = sub.add_parser(
        "push", help=f"send the latest fixes to the OwnTracks URLs in {OWNTRACKS}"
    )
    p.set_defaults(func=cmd_push)

    p = sub.add_parser("login", help="sign in to Apple again")
    p.set_defaults(func=cmd_login)

    p = sub.add_parser("new", help="create keys for a new device")
    p.add_argument("name")
    p.set_defaults(func=cmd_new)

    p = sub.add_parser("icloud-login", help="sign in to iCloud's Find My (2FA once)")
    p.set_defaults(func=cmd_icloud_login)

    p = sub.add_parser("icloud-link", help="put iCloud devices on the map")
    p.add_argument("--reset", action="store_true", help="relink every device")
    p.add_argument("--out", help=f"output file (default: {CONFIG}/icloud_import.json)")
    p.set_defaults(func=cmd_icloud_link)

    p = sub.add_parser(
        "export", help="expand accessory rolling keys into a map-import file"
    )
    p.add_argument("name", nargs="?", help="only this accessory")
    p.add_argument("--back", type=int, default=7, help="days of past keys (default: 7)")
    p.add_argument(
        "--forward", type=int, default=7, help="days of future keys (default: 7)"
    )
    p.add_argument(
        "--out", help=f"output file (default: {CONFIG}/accessories_import.json)"
    )
    p.set_defaults(func=cmd_export)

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
