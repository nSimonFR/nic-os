"""Bind Dolphin's GameCube ports and Wiimotes to the connected controllers.

Steam reorders its virtual pads when a game starts (the Deck moves from slot 0 to
last), so ports are bound to the physical controllers by name, in connection order;
Steam does not grab them. The Deck's own controls (a Steam virtual pad, "pad N" = Steam slot N)
take port 1 handheld, on their slot from virtualgamepadinfo.txt. Docked they take the port
after the external controllers, where Steam moves them in game. Four external controllers
take every port and leave the Deck out. Bindings come from <ini>.nic-template (Xbox layout),
made once from port 1: edit that file to change them.
Docked on a TV, Dolphin renders at 3x (1920 wide, the Steam tiles run at Native); 2x handheld.
A machine without a built-in screen (beast) is no Deck: controllers only, keyboard hotkeys,
resolution follows the window, and the 16:9 codes RomM brings replace RetroDECK's widescreen hack.
"""

import os
import pathlib
import re
import time

D = pathlib.Path.home() / ".var/app/net.retrodeck.retrodeck/config/dolphin-emu"
GAMES = (
    pathlib.Path.home()
    / ".var/app/net.retrodeck.retrodeck/data/dolphin-emu/GameSettings"
)
SLOTS = pathlib.Path.home() / ".local/share/Steam/config/virtualgamepadinfo.txt"
# Wii games that take GameCube controllers: emulated Wiimotes off, so the pads are GC pads.
GC_PAD_WII = ["RMCP01"]  # Mario Kart Wii
# Template inputs (Xbox layout: DualSense, Xbox and Steam's pads) for pads with another layout,
# from Steam's SDL mapping. Dolphin names buttons of BTN_JOYSTICK pads "Button N", same as SDL.
# Twin USB PS2 Adapter: a:b2 b:b1 x:b3 y:b0 L1:b6 R1:b7 L2:b4 R2:b5 back:b8 start:b9 L3:b10 R3:b11,
# sticks a0 a1 / a3 a2, d-pad hat.
LAYOUTS = {
    "0810:0001": {
        "SOUTH": "Button 2",
        "EAST": "Button 1",
        "WEST": "Button 3",
        "NORTH": "Button 0",
        "TL": "Button 6",
        "TR": "Button 7",
        "SELECT": "Button 8",
        "START": "Button 9",
        "THUMBL": "Button 10",
        "THUMBR": "Button 11",
        "TL2": "Button 4",
        "TR2": "Button 5",
        "Full Axis 2+": "Button 4",
        "Full Axis 5+": "Button 5",
        "Axis 2+": "Button 4",
        "Axis 5+": "Button 5",
        "Axis 4-": "Axis 2-",
        "Axis 4+": "Axis 2+",
        "Axis 6-": "Axis 4-",
        "Axis 6+": "Axis 4+",
        "Axis 7-": "Axis 5-",
        "Axis 7+": "Axis 5+",
    },
}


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


def controllers():
    """(Dolphin device, vendor:product) of each physical gamepad, in connection order."""
    seen, out = {}, []
    for block in pathlib.Path("/proc/bus/input/devices").read_text().split("\n\n"):
        name = re.search(r'^N: Name="(.*)"', block, re.M)
        ids = re.search(r"Vendor=(\w+) Product=(\w+)", block)
        if not (name and ids and re.search(r"\bjs\d+", block)):
            continue
        name = name[1].strip()
        if (
            ids[1] == "28de"
            or name.startswith("Microsoft X-Box 360 pad")
            or re.search(r"Motion Sensors|Touchpad|Mouse", name)
        ):
            continue  # the Deck, Steam's virtual pads, side nodes Dolphin merges, Sunshine's mouse
        index = seen[name] = seen.get(name, -1) + 1
        out.append((f"evdev/{index}/{name}", f"{ids[1]}:{ids[2]}"))
    return out


def deck_slot():
    """Steam slot of the Deck's own controls, 0 when Steam has not listed them."""
    text = SLOTS.read_text() if SLOTS.exists() else ""
    for number, body in re.findall(r"\[slot (\d+)\]([^\[]*)", text):
        if re.search(r"^type=steam$", body, re.M):
            return int(number)
    return 0


def adapt(body, layout):
    return (
        re.sub(r"`([^`]*)`", lambda m: f"`{layout.get(m[1], m[1])}`", body)
        if layout
        else body
    )


def remap(name, section, slots, enable):
    f = D / name
    sections = re.split(r"(?m)^(?=\[)", f.read_text())
    template = D / f"{name}.nic-template"
    if not template.exists():
        first = next(s for s in sections if s.startswith(f"[{section}1]"))
        template.write_text(
            re.sub(r"^Device = .*\n", "", first.split("\n", 1)[1], flags=re.M)
        )
    body = template.read_text().rstrip("\n")
    rest = [s for s in sections if s and not re.match(rf"\[{section}\d\]", s)]
    out = []
    for i, slot in enumerate(slots):
        device, ids = slot or (f"evdev/0/Microsoft X-Box 360 pad {i}", None)
        b = enable(adapt(body, LAYOUTS.get(ids)), slot is not None)
        out.append(f"[{section}{i + 1}]\nDevice = {device}\n{b}\n")
    write(f, "".join(out) + "".join(rest))


# Dolphin reads the ports at start and writes Dolphin.ini back on exit.
while dolphin_running():
    time.sleep(2)

if not (D / "GCPadNew.ini").exists():
    raise SystemExit(0)

is_deck = any(pathlib.Path("/sys/class/drm").glob("card*-eDP-1"))
docked = any(
    c.name != "card0-eDP-1" and (c / "status").read_text().strip() == "connected"
    for c in pathlib.Path("/sys/class/drm").glob("card*-*")
    if (c / "status").exists()
)
pads = controllers()[:4]
if is_deck and len(pads) < 4:
    deck = len(pads) if docked else deck_slot()
    pads.insert(
        len(pads) if docked else 0, (f"evdev/0/Microsoft X-Box 360 pad {deck}", None)
    )
slots = pads + [None] * (4 - len(pads))

remap("GCPadNew.ini", "GCPad", slots, lambda b, on: b)
remap(
    "WiimoteNew.ini",
    "Wiimote",
    slots,
    lambda b, on: re.sub(r"^Source = .*$", f"Source = {1 if on else 0}", b, flags=re.M),
)

if is_deck:  # elsewhere they stay on the keyboard (Ctrl+Q quits)
    hk = D / "Hotkeys.ini"
    hotkeys = next(
        (dev for dev, ids in pads if ids not in LAYOUTS), pads[0][0]
    )  # bound in the Xbox layout
    write(
        hk,
        re.sub(
            r"^Device = .*$", f"Device = {hotkeys}", hk.read_text(), count=1, flags=re.M
        ),
    )

ini = D / "Dolphin.ini"
text = ini.read_text()
for i, slot in enumerate(slots):
    text = re.sub(
        rf"^SIDevice{i} = .*$",
        f"SIDevice{i} = {0 if slot is None else 6}",
        text,
        flags=re.M,
    )
if not is_deck:
    text = re.sub(r"^EnableCheats = .*$", "EnableCheats = True", text, flags=re.M)
write(ini, text)

gfx = D / "GFX.ini"
scale = (3 if docked else 2) if is_deck else 0  # 0: the window's size
text = re.sub(
    r"^InternalResolution = .*$",
    f"InternalResolution = {scale}",
    gfx.read_text(),
    flags=re.M,
)
if not is_deck:
    text = re.sub(r"^wideScreenHack = .*$", "wideScreenHack = False", text, flags=re.M)
write(gfx, text)

for game in GC_PAD_WII:
    f = GAMES / f"{game}.ini"
    text = re.sub(
        r"^\[Controls\]\n(?:(?!\[).*\n?)*",
        "",
        f.read_text() if f.exists() else "",
        flags=re.M,
    )
    write(
        f,
        text.rstrip("\n")
        + "\n[Controls]\n"
        + "".join(f"WiimoteSource{i} = 0\n" for i in range(4)),
    )
print(
    "ports:", [s[0] if s else "off" for s in slots], "docked" if docked else "handheld"
)
