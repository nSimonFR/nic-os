#!/usr/bin/env python3
"""Advertise one OpenHaystack / Find My offline-finding key over BLE (raw HCI, stdlib only).

Standard LE commands only: OpenHaystack's HCI.py sets the address with a Broadcom
vendor command, which the Deck's Realtek chip does not have.
Needs CAP_NET_RAW (the systemd unit grants it to deck).
"""

import argparse
import base64
import socket
import struct
import sys
import time

OGF_LE = 0x08
OCF_SET_RANDOM_ADDR = 0x0005
OCF_SET_ADV_PARAMS = 0x0006
OCF_SET_ADV_DATA = 0x0008
OCF_SET_ADV_ENABLE = 0x000A

BTPROTO_HCI = 1
SOL_HCI = 0
HCI_FILTER = 2


def command(sock, ocf, params=b""):
    opcode = (OGF_LE << 10) | ocf
    sock.send(struct.pack("<BHB", 0x01, opcode, len(params)) + params)
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline:
        try:
            ev = sock.recv(260)
        except TimeoutError:
            break
        # 0x04 event packet; 0x0e command complete: ncmd, opcode, status
        if (
            len(ev) >= 7
            and ev[0] == 0x04
            and ev[1] == 0x0E
            and struct.unpack_from("<H", ev, 4)[0] == opcode
        ):
            return ev[6]
    raise RuntimeError(f"no response to LE command {ocf:#06x}")


def check(status, what):
    if status != 0:
        raise RuntimeError(f"{what}: HCI status {status:#04x}")


def payload(key):
    # AD: manufacturer data, Apple, offline-finding type 0x12 len 0x19
    return b"\x1e\xff\x4c\x00\x12\x19\x00" + key[6:28] + bytes([key[0] >> 6, 0])


def advertise(sock, key, interval_ms):
    addr = bytearray(key[:6])
    addr[0] |= 0b11000000
    units = int(interval_ms / 0.625)  # LE advertising interval unit
    adv = payload(key)
    check(command(sock, OCF_SET_ADV_ENABLE, b"\x00"), "disable advertising")
    check(command(sock, OCF_SET_RANDOM_ADDR, bytes(addr[::-1])), "set random address")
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
    return addr.hex(":")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument(
        "--key-file",
        required=True,
        help="file holding the base64 advertisement key (28 bytes)",
    )
    ap.add_argument("--hci", type=int, default=0)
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
        SOL_HCI, HCI_FILTER, struct.pack("<IIIHxx", 1 << 0x04, 1 << 0x0E, 0, 0)
    )
    sock.bind((args.hci,))
    sock.settimeout(2)
    while True:
        try:
            print("advertising as", advertise(sock, key, args.interval_ms), flush=True)
        except RuntimeError as e:
            print("error:", e, file=sys.stderr, flush=True)
            if args.refresh == 0:
                sys.exit(1)
        if args.refresh == 0:
            return
        time.sleep(args.refresh)


if __name__ == "__main__":
    main()
