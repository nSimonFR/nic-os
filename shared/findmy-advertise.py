#!/usr/bin/env python3
"""Advertise one OpenHaystack / Find My offline-finding key over BLE (raw HCI, stdlib only).

Standard LE commands only: OpenHaystack's HCI.py sets the address with a Broadcom
vendor command, which the Deck's Qualcomm chip does not have. Extended advertising on
the controller's last set when supported: once the kernel uses extended commands (the
Deck does), legacy ones fail with Command Disallowed. Legacy commands otherwise.
Needs CAP_NET_RAW (the systemd unit grants it to deck).
"""

import argparse
import base64
import os
import socket
import struct
import sys
import time

OGF_LE = 0x08
OCF_SET_RANDOM_ADDR = 0x0005
OCF_SET_ADV_PARAMS = 0x0006
OCF_SET_ADV_DATA = 0x0008
OCF_SET_ADV_ENABLE = 0x000A
OCF_SET_EXT_ADV_RANDOM_ADDR = 0x0035
OCF_SET_EXT_ADV_PARAMS = 0x0036
OCF_SET_EXT_ADV_DATA = 0x0037
OCF_SET_EXT_ADV_ENABLE = 0x0039
OCF_READ_NUM_ADV_SETS = 0x003B
UNKNOWN_COMMAND = 0x01
COMMAND_DISALLOWED = 0x0C
UNKNOWN_ADV_ID = 0x42

BTPROTO_HCI = 1
SOL_HCI = 0
HCI_FILTER = 2


def command(sock, ocf, params=b""):
    """Send an LE command; return (status, return parameters)."""
    opcode = (OGF_LE << 10) | ocf
    sock.send(struct.pack("<BHB", 0x01, opcode, len(params)) + params)
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline:
        try:
            ev = sock.recv(260)
        except TimeoutError:
            break
        if len(ev) < 7 or ev[0] != 0x04:
            continue
        # Command Complete: ncmd, opcode, status, params
        if ev[1] == 0x0E and struct.unpack_from("<H", ev, 4)[0] == opcode:
            return ev[6], ev[7:]
        # Command Status (how a controller may reject an unknown command): status, ncmd, opcode
        if ev[1] == 0x0F and struct.unpack_from("<H", ev, 5)[0] == opcode and ev[3]:
            return ev[3], b""
    raise RuntimeError(f"no response to LE command {ocf:#06x}")


def check(result, what, ok=(0,)):
    status = result[0]
    if status not in ok:
        raise RuntimeError(f"{what}: HCI status {status:#04x}")


def payload(key):
    # AD: manufacturer data, Apple, offline-finding type 0x12 len 0x19
    return b"\x1e\xff\x4c\x00\x12\x19\x00" + key[6:28] + bytes([key[0] >> 6, 0])


def advertise_legacy(sock, addr, adv, units):
    # Cypress (rpi5) answers 0x0c (Command Disallowed) when advertising is already off.
    check(
        command(sock, OCF_SET_ADV_ENABLE, b"\x00"),
        "disable advertising",
        ok=(0, COMMAND_DISALLOWED),
    )
    check(command(sock, OCF_SET_RANDOM_ADDR, addr), "set random address")
    # ADV_NONCONN_IND, random own address, all channels, no filter
    params = struct.pack(
        "<HHBBB6sBB", units, units, 0x03, 0x01, 0x00, bytes(6), 0x07, 0x00
    )
    check(command(sock, OCF_SET_ADV_PARAMS, params), "set advertising parameters")
    check(
        command(sock, OCF_SET_ADV_DATA, bytes([len(adv)]) + adv.ljust(31, b"\x00")),
        "set advertising data",
    )
    check(command(sock, OCF_SET_ADV_ENABLE, b"\x01"), "enable advertising")
    return "legacy"


def advertise_extended(sock, addr, adv, units, handle):
    def enable(on):
        return command(
            sock, OCF_SET_EXT_ADV_ENABLE, struct.pack("<BBBHB", on, 1, handle, 0, 0)
        )

    check(enable(0), "disable advertising set", ok=(0, UNKNOWN_ADV_ID))
    # Legacy ADV_NONCONN_IND PDU (iPhones listen for legacy), random own address,
    # all channels, no filter, no tx power preference, LE 1M.
    params = struct.pack(
        "<BH3s3sBBB6sBbBBBBB",
        handle,
        0x0010,
        units.to_bytes(3, "little"),
        units.to_bytes(3, "little"),
        0x07,
        0x01,
        0x00,
        bytes(6),
        0x00,
        0x7F,
        0x01,
        0x00,
        0x01,
        0x00,
        0x00,
    )
    check(command(sock, OCF_SET_EXT_ADV_PARAMS, params), "set advertising parameters")
    check(
        command(sock, OCF_SET_EXT_ADV_RANDOM_ADDR, bytes([handle]) + addr),
        "set random address",
    )
    check(
        command(
            sock, OCF_SET_EXT_ADV_DATA, bytes([handle, 0x03, 0x01, len(adv)]) + adv
        ),
        "set advertising data",
    )
    check(enable(1), "enable advertising set")
    if handle > 1:
        hide_from_suspend(sock, params, handle - 1)
    return f"extended set {handle}"


def hide_from_suspend(sock, params, decoy):
    """Make the kernel forget that the controller advertises, so sleep leaves it alone.

    Before suspend, hci_suspend_sync() disables every advertising set, but only when its
    HCI_LE_ADV flag is up. Our enable command raised it; disabling any one set clears it
    when the kernel has no advertisement of its own. So configure a second set, never
    enabled, and disable that one: ours stays on air. The controller must also stay
    powered in sleep: the OLED Deck's does (Qualcomm on UART, tested 2026-12-30).
    """
    check(
        command(sock, OCF_SET_EXT_ADV_PARAMS, bytes([decoy]) + params[1:]),
        "set decoy parameters",
    )
    check(
        command(sock, OCF_SET_EXT_ADV_ENABLE, struct.pack("<BBBHB", 0, 1, decoy, 0, 0)),
        "disable decoy set",
    )


def advertising_sets(sock):
    """Number of extended advertising sets, 0 when only legacy commands exist.

    Ask once per start: on the rpi5 (no extended advertising) the kernel logs
    "unexpected cc 0x203b" at error level for every such question.
    """
    status, ret = command(sock, OCF_READ_NUM_ADV_SETS)
    if status == 0 and ret and ret[0]:
        return ret[0]
    if status == UNKNOWN_COMMAND:
        return 0
    raise RuntimeError(f"read advertising sets: HCI status {status:#04x}")


def advertise(sock, key, interval_ms, sets):
    addr = bytearray(key[:6])
    addr[0] |= 0b11000000
    units = int(interval_ms / 0.625)  # LE advertising interval unit
    adv = payload(key)
    if sets:
        # The kernel numbers its sets from 1 up; the last one is the least likely to clash.
        mode = advertise_extended(sock, bytes(addr[::-1]), adv, units, sets - 1)
    else:
        mode = advertise_legacy(sock, bytes(addr[::-1]), adv, units)
    return f"{addr.hex(':')} ({mode})"


def first_controller(sysfs="/sys/class/bluetooth"):
    """Lowest hciN present: a resume from hibernation renumbers them (beast: 0 -> 1, 2)."""
    # Connections are listed beside the controllers, as hci0:11.
    found = [int(n[3:]) for n in os.listdir(sysfs) if n[3:].isdigit()]
    if not found:
        sys.exit("no Bluetooth controller")
    return min(found)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument(
        "--key-file",
        required=True,
        help="file holding the base64 advertisement key (28 bytes)",
    )
    ap.add_argument("--hci", type=int, help="default: the first one present")
    ap.add_argument("--interval-ms", type=int, default=2000)
    ap.add_argument(
        "--refresh",
        type=int,
        default=60,
        help="re-apply every N seconds (a controller reset clears it); 0 = once",
    )
    args = ap.parse_args()

    with open(args.key_file) as f:
        key = base64.b64decode(f.read().strip())
    if len(key) != 28:
        sys.exit(f"advertisement key must be 28 bytes, got {len(key)}")

    sock = socket.socket(socket.AF_BLUETOOTH, socket.SOCK_RAW, BTPROTO_HCI)
    sock.setsockopt(
        SOL_HCI,
        HCI_FILTER,
        struct.pack("<IIIHxx", 1 << 0x04, (1 << 0x0E) | (1 << 0x0F), 0, 0),
    )
    sock.bind((first_controller() if args.hci is None else args.hci,))
    sock.settimeout(2)
    sets = None
    while True:
        try:
            if sets is None:
                sets = advertising_sets(sock)
            mode = advertise(sock, key, args.interval_ms, sets)
            print("advertising as", mode, flush=True)
        except RuntimeError as e:
            print("error:", e, file=sys.stderr, flush=True)
            if args.refresh == 0:
                sys.exit(1)
        if args.refresh == 0:
            return
        time.sleep(args.refresh)


if __name__ == "__main__":
    main()
