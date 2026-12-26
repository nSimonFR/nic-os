"""Map Dolphin's GameCube ports and Wiimotes to Steam's virtual pads.

Virtual pad N is Steam slot N; Steam reshuffles slots as controllers come and go and
lists them in virtualgamepadinfo.txt. External controllers take ports 1..N in slot
order, the Deck (type=steam) the next one. Port 1's bindings are copied to every port.
"""
import os
import pathlib
import re
import time

D = pathlib.Path.home() / ".var/app/net.retrodeck.retrodeck/config/dolphin-emu"
INFO = pathlib.Path.home() / ".local/share/Steam/config/virtualgamepadinfo.txt"


def dolphin_running():
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            if pathlib.Path(f"/proc/{pid}/comm").read_text().strip() == "dolphin-emu":
                return True
        except OSError:
            pass
    return False


def dev(p):
    return f"evdev/0/Microsoft X-Box 360 pad {p}"


def remap(name, section, slots, enable):
    f = D / name
    text = f.read_text()
    sections = re.split(r"(?m)^(?=\[)", text)
    first = next(s for s in sections if s.startswith(f"[{section}1]"))
    body = re.sub(r"^Device = .*\n", "", first.split("\n", 1)[1], flags=re.M).rstrip("\n")
    rest = [s for s in sections if s and not re.match(rf"\[{section}\d\]", s)]
    out = []
    for i, p in enumerate(slots):
        b = enable(body, p is not None)
        out.append(f"[{section}{i + 1}]\nDevice = {dev(i if p is None else p)}\n{b}\n")
    f.write_text("".join(out) + "".join(rest))


# Dolphin reads the ports at start and writes Dolphin.ini back on exit.
while dolphin_running():
    time.sleep(2)

if not (D / "GCPadNew.ini").exists():
    raise SystemExit(0)

devices = pathlib.Path("/proc/bus/input/devices").read_text()
pads = sorted(int(n) for n in re.findall(r'^N: Name="Microsoft X-Box 360 pad (\d+)"', devices, re.M))
info = INFO.read_text() if INFO.exists() else ""
deck = {int(s) for s, body in re.findall(r"^\[slot (\d+)\]\n((?:[^\[].*\n?)*)", info, re.M) if "type=steam" in body}
order = (sorted(pads, key=lambda p: (p in deck, p)) or [0])[:4]
slots = order + [None] * (4 - len(order))

remap("GCPadNew.ini", "GCPad", slots, lambda b, on: b)
remap("WiimoteNew.ini", "Wiimote", slots,
      lambda b, on: re.sub(r"^Source = .*$", f"Source = {1 if on else 0}", b, flags=re.M))

hk = D / "Hotkeys.ini"
hk.write_text(re.sub(r"^Device = .*$", f"Device = {dev(order[0])}", hk.read_text(), count=1, flags=re.M))

ini = D / "Dolphin.ini"
text = ini.read_text()
for i, p in enumerate(slots):
    text = re.sub(rf"^SIDevice{i} = .*$", f"SIDevice{i} = {0 if p is None else 6}", text, flags=re.M)
ini.write_text(text)
print("ports:", ["off" if p is None else f"pad {p}" for p in slots])
