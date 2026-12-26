"""Map Dolphin's GameCube ports and Wiimotes to Steam's virtual pads.

Virtual pad N is Steam slot N; Steam reshuffles slots as controllers come and go and
lists them in virtualgamepadinfo.txt. External controllers take ports 1..N in slot
order; the Deck (type=steam) only plays when nothing else is connected.
Port 1's bindings are copied to every port.
Docked on a TV, Dolphin renders at 3x (1920 wide, the Steam tiles run at Native); 2x handheld.
"""
import os
import pathlib
import re
import time

D = pathlib.Path.home() / ".var/app/net.retrodeck.retrodeck/config/dolphin-emu"
INFO = pathlib.Path.home() / ".local/share/Steam/config/virtualgamepadinfo.txt"
GAMES = pathlib.Path.home() / ".var/app/net.retrodeck.retrodeck/data/dolphin-emu/GameSettings"
# Wii games that take GameCube controllers: emulated Wiimotes off, so the pads are GC pads.
GC_PAD_WII = ["RMCP01"]  # Mario Kart Wii


def dolphin_running():
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            if pathlib.Path(f"/proc/{pid}/comm").read_text().strip() == "dolphin-emu":
                return True
        except OSError:
            pass
    return False


def write(f, text):
    # Dolphin may be starting and reading these files.
    if not f.exists() or f.read_text() != text:
        tmp = f.with_suffix(".tmp")
        tmp.write_text(text)
        tmp.replace(f)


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
    write(f, "".join(out) + "".join(rest))


# Dolphin reads the ports at start and writes Dolphin.ini back on exit.
while dolphin_running():
    time.sleep(2)

if not (D / "GCPadNew.ini").exists():
    raise SystemExit(0)

devices = pathlib.Path("/proc/bus/input/devices").read_text()
pads = sorted(int(n) for n in re.findall(r'^N: Name="Microsoft X-Box 360 pad (\d+)"', devices, re.M))
info = INFO.read_text() if INFO.exists() else ""
deck = {int(s) for s, body in re.findall(r"^\[slot (\d+)\]\n((?:[^\[].*\n?)*)", info, re.M) if "type=steam" in body}
order = ([p for p in pads if p not in deck] or pads or [0])[:4]
slots = order + [None] * (4 - len(order))

remap("GCPadNew.ini", "GCPad", slots, lambda b, on: b)
remap("WiimoteNew.ini", "Wiimote", slots,
      lambda b, on: re.sub(r"^Source = .*$", f"Source = {1 if on else 0}", b, flags=re.M))

hk = D / "Hotkeys.ini"
write(hk, re.sub(r"^Device = .*$", f"Device = {dev(order[0])}", hk.read_text(), count=1, flags=re.M))

ini = D / "Dolphin.ini"
text = ini.read_text()
for i, p in enumerate(slots):
    text = re.sub(rf"^SIDevice{i} = .*$", f"SIDevice{i} = {0 if p is None else 6}", text, flags=re.M)
write(ini, text)

docked = any(c.name != "card0-eDP-1" and (c / "status").read_text().strip() == "connected"
             for c in pathlib.Path("/sys/class/drm").glob("card*-*") if (c / "status").exists())
gfx = D / "GFX.ini"
write(gfx, re.sub(r"^InternalResolution = .*$", f"InternalResolution = {3 if docked else 2}", gfx.read_text(), flags=re.M))

for game in GC_PAD_WII:
    f = GAMES / f"{game}.ini"
    text = re.sub(r"^\[Controls\]\n(?:(?!\[).*\n?)*", "", f.read_text() if f.exists() else "", flags=re.M)
    write(f, text.rstrip("\n") + "\n[Controls]\n" + "".join(f"WiimoteSource{i} = 0\n" for i in range(4)))
print("ports:", ["off" if p is None else f"pad {p}" for p in slots], "docked" if docked else "handheld")
