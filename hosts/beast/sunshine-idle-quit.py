"""Quit the app Sunshine streams once its virtual input has been idle for IDLE_SECONDS.

Moonlight leaves the app running when the client goes away without quitting (Deck put down,
Wi-Fi lost, Deck kept awake on AC), so a game could run all night. Idle means no event from
any "Sunshine ..." input device (the pad Moonlight forwards; an untouched Deck sends none).
With no client connected those devices are gone, so that counts as idle too.
Closing goes through Sunshine's API, so the app's undo commands run (vodka-kill.sh, ...).
"""

import base64
import os
import re
import select
import ssl
import sys
import time
import urllib.request

IDLE = int(os.environ.get("IDLE_SECONDS", "900"))
PASSWORD_FILE = os.environ["SUNSHINE_PASSWORD_FILE"]
USER = os.environ.get("SUNSHINE_USER", "nsimon")
EVENT_SIZE = 24  # struct input_event on 64-bit


def log(msg):
    print(msg, flush=True)


def app_running():
    with urllib.request.urlopen("http://127.0.0.1:47989/serverinfo", timeout=5) as r:
        m = re.search(rb"<currentgame>(\d+)</currentgame>", r.read())
    return bool(m and m.group(1) != b"0")


def close_app():
    with open(PASSWORD_FILE) as f:
        password = f.read().strip()
    token = base64.b64encode(f"{USER}:{password}".encode()).decode()
    req = urllib.request.Request(
        "https://127.0.0.1:47990/api/apps/close",
        method="POST",
        data=b"",
        headers={"Authorization": f"Basic {token}"},
    )
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE  # Sunshine's self-signed certificate, on localhost
    with urllib.request.urlopen(req, timeout=30, context=ctx) as r:
        return r.read().decode(errors="replace")


def sunshine_devices():
    """Event node paths of the input devices Sunshine created."""
    with open("/proc/bus/input/devices") as f:
        blocks = f.read().split("\n\n")
    paths = []
    for b in blocks:
        name = re.search(r'^N: Name="(.*)"$', b, re.M)
        ev = re.search(r"^H: Handlers=.*\b(event\d+)\b", b, re.M)
        if name and ev and name.group(1).startswith("Sunshine"):
            paths.append("/dev/input/" + ev.group(1))
    return paths


def main():
    fds = {}  # path -> fd
    last_input = time.monotonic()
    was_running = False
    while True:
        for path in set(sunshine_devices()) - set(fds):
            try:
                fds[path] = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
            except OSError as e:
                log(f"cannot open {path}: {e}")
        ready, _, _ = select.select(list(fds.values()), [], [], 10)
        for fd in ready:
            try:
                data = os.read(fd, EVENT_SIZE * 64)
            except OSError:  # device removed (client left)
                data = b""
            if not data:
                path = next(p for p, f in fds.items() if f == fd)
                os.close(fds.pop(path))
                continue
            # Any event besides EV_SYN (type 0) is input.
            if any(
                int.from_bytes(data[i + 16 : i + 18], "little")
                for i in range(0, len(data), EVENT_SIZE)
            ):
                last_input = time.monotonic()

        try:
            running = app_running()
        except OSError as e:
            log(f"serverinfo: {e}")
            continue
        if running and not was_running:
            last_input = time.monotonic()  # the idle clock starts with the app
        was_running = running
        if running and time.monotonic() - last_input >= IDLE:
            log(f"no input for {IDLE // 60} min, closing the app")
            try:
                log(close_app())
            except OSError as e:
                log(f"close failed: {e}")
            last_input = time.monotonic()  # retry after another full period at most


if __name__ == "__main__":
    sys.exit(main())
