#!/usr/bin/env python3
"""findmy: locate your own OpenHaystack-style Find My tags and Apple accessories.

Every tag is a macless-haystack-format devices file in ~/.config/findmy/<name>_devices.json
(private key included, keep it 0600). Apple stores the location reports that iPhones
upload for about 7 days; this signs in to Apple once and decrypts them locally.

Apple accessories (AirTags, UGREEN/Chipolo trackers, AirPods, iDevices) roll their key
every 15 min, so they can't be a static devices file. Their master secret lives in a
serialised FindMyAccessory file at ~/.config/findmy/accessories/<id>.json (0600),
decrypted once from a paired Mac's Find My store.

iPhones, Macs and AirPods also report their own position to iCloud, which is what
icloud.com/find shows. `icloud-login` signs in to that service (2FA once; the
session lives in ~/.config/findmy/icloud/).

`push` sends every device's latest fix to OwnTracks endpoints (Home Assistant's map).

The anisette comes from Apple's macOS 26.7.1 `adid` (x86_64), run in an emulator.
Apple's binary is not redistributable, so it is not packaged: extract it once from
Apple's macOS 26.7.1 update and put it at ~/.config/findmy/adid-26.7.1.x86_64.
"""

from __future__ import annotations

import argparse
import getpass
import hashlib
import json
import os
import sys
import time
from datetime import datetime
from pathlib import Path

CONFIG = Path.home() / ".config/findmy"
# Master secrets of paired Apple accessories (FindMyAccessory JSON), one per file.
ACCESSORIES = CONFIG / "accessories"
# {accessory name: time of its last full search that found nothing} (cmd_push).
SILENT = CONFIG / "silent.json"
FULL_SEARCH_S = 86400
# Keys in one Apple request, so the newest ~3 days of an accessory's keys.
BATCH = 290
# Apple session tokens, the emulated Mac's identity and the password: 0600 only.
ACCOUNT = CONFIG / "account.json"
ADID = Path(os.environ.get("MACOS_ADI_BINARY", CONFIG / "adid-26.7.1.x86_64"))
ADID_SHA256 = "4b6b320f08edcf5d65ed1141399b76a8d9323fee2045c577c5d2f30f35a5dae1"
# iCloud web session (pyicloud cookies), 0700.
ICLOUD = CONFIG / "icloud"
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


def save_alignments(accessories: dict[str, object]) -> None:
    """Store the key index each accessory was last seen at.

    Without it every search restarts from the index of the original export.
    """
    aligned = {a.identifier: a.to_json() for a in accessories.values()}
    for path in ACCESSORIES.glob("*.json"):
        blob = json.loads(path.read_text())
        old = blob["accessory"]
        new = aligned.get(old.get("identifier"))
        if not new or new["alignment_index"] == old.get("alignment_index"):
            continue
        for k in ("alignment_date", "alignment_index"):
            old[k] = new[k]
        # Atomic: the file holds the accessory's only copy of its master key here.
        tmp = path.with_suffix(".tmp")
        write_private(tmp, json.dumps(blob, indent=1))
        os.replace(tmp, path)


def newest_batch_only(accessory) -> None:
    """Limit the next search to the newest BATCH keys: one request."""
    full = accessory.get_min_index
    now = datetime.now().astimezone()
    accessory.get_min_index = lambda dt: max(
        full(dt), accessory.get_max_index(now) - BATCH + 1
    )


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
        save_alignments(accessories)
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


def cmd_icloud_login(_args) -> int:
    api = icloud(interactive=True)
    names = ", ".join(d.name for d in api.devices)
    print(f"Signed in to iCloud. Devices: {names or 'none'}.")
    return 0


def cmd_push(args) -> int:
    """Send each device's latest fix to OwnTracks HTTP endpoints (Home Assistant, Dawarich).

    Covers the tags and accessories whose keys are on this machine, and the iCloud
    devices of the account signed in with `icloud-login`. One OwnTracks location per device, with the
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
        # An accessory nobody has seen for a week is searched in full (thousands of
        # keys) once a day; in between, only where it would show up if it came back.
        try:
            silent = json.loads(SILENT.read_text())
        except (OSError, ValueError):
            silent = {}
        now = time.time()
        quick = {n for n in accessories if now - silent.get(n, 0) < FULL_SEARCH_S}
        for n in quick:
            newest_batch_only(accessories[n])
        acc = account(interactive=False)
        try:
            history = acc.fetch_location_history([src for _, src in sources])
            save_alignments(accessories)
        finally:
            save(acc)
        for n, src in accessories.items():
            if history.get(src):
                silent.pop(n, None)
            elif n not in quick:
                silent[n] = now
        write_private(SILENT, json.dumps(silent))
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
    # A failed sign-in waits an hour: each retry pops a 2FA prompt on Nico's devices.
    stamp = CONFIG / "icloud_failed"
    if ICLOUD.is_dir() and not (
        stamp.exists() and time.time() - stamp.stat().st_mtime < 3600
    ):
        try:
            positions = icloud_positions(icloud(), locate=True)
            stamp.unlink(missing_ok=True)
        except BaseException as e:  # noqa: BLE001 - die() raises SystemExit
            print(f"findmy: iCloud: {e}", file=sys.stderr)
            stamp.touch()
            positions = {}
        for pos in positions.values():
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
                # Host only: the path holds HA's webhook id, which works as a password.
                host = urllib.parse.urlsplit(url).netloc.rpartition("@")[2]
                print(f"findmy: {name} -> {host}: {e}", file=sys.stderr)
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
