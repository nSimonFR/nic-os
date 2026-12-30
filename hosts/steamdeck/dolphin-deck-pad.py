"""Give Dolphin one fixed device for the Deck's own controls.

Steam moves the Deck to another virtual pad when a game starts and writes the new order
to virtualgamepadinfo.txt only seconds later, but Dolphin reads its bindings at start. While Dolphin
runs, this forwards the pad of the Deck's current slot to "Nic Deck pad". No rumble.
"""

import pathlib
import re
import select
import time

import evdev
from evdev import ecodes

SLOTS = pathlib.Path.home() / ".local/share/Steam/config/virtualgamepadinfo.txt"
NAME = "Nic Deck pad"


def dolphin_running():
    for comm in pathlib.Path("/proc").glob("[0-9]*/comm"):
        try:
            if comm.read_text().strip() == "dolphin-emu":
                return True
        except OSError:
            pass
    return False


def deck_pad():
    """Path of the virtual pad that carries the Deck's controls, None if absent."""
    text = SLOTS.read_text() if SLOTS.exists() else ""
    slot = next(
        (
            n
            for n, body in re.findall(r"\[slot (\d+)\]([^\[]*)", text)
            if re.search(r"^type=steam$", body, re.M)
        ),
        "0",
    )
    devices = pathlib.Path("/proc/bus/input/devices").read_text()
    pad = re.search(
        rf'Name="Microsoft X-Box 360 pad {slot}"\n(?:.+\n)*?H: .*?(event\d+)', devices
    )
    return f"/dev/input/{pad[1]}" if pad else None


def release(out, state):
    """Let go of everything the previous pad held."""
    for (kind, code), value in state.items():
        if value:
            out.write(kind, code, 0)
    out.syn()
    state.clear()


def relay():
    source = out = None
    state = {}
    checked = 0
    try:
        while True:
            if time.monotonic() - checked > 1:
                checked = time.monotonic()
                if not dolphin_running():
                    return
                path = deck_pad()
                if path != (source and source.path):
                    if source:
                        source.close()
                        release(out, state)
                    source = evdev.InputDevice(path) if path else None
                    print("Deck on", source and source.name, flush=True)
                    if source and not out:
                        caps = source.capabilities()
                        caps = {
                            k: caps[k]
                            for k in (ecodes.EV_KEY, ecodes.EV_ABS)
                            if k in caps
                        }
                        # Steam ignores its own vendor:product, so it adds no pad for this one.
                        out = evdev.UInput(
                            caps, name=NAME, vendor=0x28DE, product=0x11FF
                        )
            if not source:
                time.sleep(0.5)
                continue
            if select.select([source], [], [], 0.5)[0]:
                for e in source.read():
                    if e.type in (ecodes.EV_KEY, ecodes.EV_ABS):
                        state[e.type, e.code] = e.value
                    if e.type in (ecodes.EV_KEY, ecodes.EV_ABS, ecodes.EV_SYN):
                        out.write_event(e)
    finally:
        if out:
            out.close()


while True:
    if dolphin_running():
        try:
            relay()
        except OSError as error:  # Steam recreates its pads at any time
            print(error, flush=True)
    time.sleep(1)
