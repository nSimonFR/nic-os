#!/usr/bin/env python3
"""Print where the Steam Deck's Find My tag was last seen.

Reads the private key from a macless-haystack devices JSON, signs in to Apple
(once; the session is saved next to the key) and decrypts the location reports
iPhones uploaded for it. Apple keeps reports for about 7 days.

macOS only: since 2026-10 Apple hands the Find My token only to a real Apple
device identity, so the sign-in uses this Mac's own anisette (native_anisette).
"""

from __future__ import annotations

import argparse
import getpass
import json
import os
import sys
from pathlib import Path

from findmy import KeyPair, LoginState
from native_anisette import native_apple_account

CONFIG = Path.home() / ".config/findmy"
# Holds Apple session tokens and the password: written 0600 only.
ACCOUNT = CONFIG / "account.json"


def load_keys(path: Path) -> list[KeyPair]:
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
    account = native_apple_account()
    email = input("Apple ID email: ")
    password = getpass.getpass("Apple ID password: ")
    if account.login(email, password) == LoginState.REQUIRE_2FA:
        # Apple answers the SMS page with 403 for this client: trusted device only.
        method = account.get_2fa_methods()[0]
        method.request()
        method.submit(input("Code shown on your iPhone/Mac: ").strip())
    if account.login_state != LoginState.LOGGED_IN:
        sys.exit(f"Sign-in stopped at {account.login_state.name}.")
    save(account)
    return account


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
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
    args = parser.parse_args()

    keys = load_keys(args.devices)
    if args.relogin or not ACCOUNT.exists():
        account = login()
    else:
        account = native_apple_account(json.loads(ACCOUNT.read_text()))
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
