"""Make the A, B, X and Y printed on the Deck press the console's A, B, X and Y.

RetroArch and most emulators follow the position on a Nintendo pad, where A and B (and X and Y)
sit the other way round. Consoles without those letters (PlayStation...) keep their positions.
RetroArch cores are found from their .info files, so a core RetroDECK adds later is covered.
Emulators rewrite these files on exit: one that is running is left for the next run.
"""

import ctypes
import json
import os
import pathlib
import re
import subprocess
import sys

HOME = pathlib.Path.home()
CONFIG = HOME / ".var/app/net.retrodeck.retrodeck/config"
CORES = (
    HOME / ".local/share/flatpak/app/net.retrodeck.retrodeck/current/active/files"
    "/retrodeck/components/retroarch/rd_extras/cores"
)
STATE = HOME / ".local/state/nic-button-labels.json"

# RetroArch button ids. A map reads: physical position -> what the core receives.
# RetroArch calls the Deck's A "b", B "a", X "y" and Y "x".
B, Y, A, X = 0, 1, 8, 9
PLAIN = {"a": A, "b": B, "x": X, "y": Y}
SWAP = {"a": B, "b": A, "x": Y, "y": X}
SWAP_AB = PLAIN | {"a": B, "b": A}
# The core reads the console's A from "b" and its B from "y".
N64 = PLAIN | {"a": Y, "y": A}
# The core reads A from "y", B from "b" and C from "a": the Deck's A, B, X become A, B, C.
SEGA = PLAIN | {"a": B, "b": Y, "y": A}

# First match on the core's file name or its console (.info "systemname").
RULES = [
    (r"mednafen_(lynx|ngp)|race|blastem", None),  # already right
    (r"Nintendo 64", N64),
    (r"genesis_plus_gx.*|picodrive|opera", SEGA),
    (r"WonderSwan.*|Jaguar", SWAP_AB),
    (
        r"(Super )?Nintendo (Entertainment System|DS).*|Game Boy.*|3DS|GameCube / Wii"
        r"|Virtual Boy|Pokemon Mini|Supervision|Mega Duck|Lynx",
        SWAP,
    ),
]
# Same cores as SEGA, for consoles whose buttons are 1 and 2: RetroArch prefers a map named
# after the ROM's folder.
NUMBERED = ["gamegear", "mark3", "mastersystem", "sg-1000"]


def running(name):
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            comm = pathlib.Path(f"/proc/{pid}/comm").read_text().strip()
        except OSError:
            continue
        if comm.lower().startswith(name):
            return True
    return False


def write(f, text):
    old = f.read_text() if f.exists() else None
    if text == old:
        return
    f.parent.mkdir(parents=True, exist_ok=True)
    tmp = f.with_name(f.name + ".nic-tmp")
    tmp.write_text(text)
    if old is not None:
        tmp.chmod(f.stat().st_mode & 0o777)
    tmp.replace(f)
    print("updated", f.relative_to(CONFIG))


def library_name(so):
    """The name RetroArch files a core's settings under; only the core itself knows it."""

    class Info(ctypes.Structure):
        _fields_ = [
            ("name", ctypes.c_char_p),
            ("version", ctypes.c_char_p),
            ("extensions", ctypes.c_char_p),
            ("fullpath", ctypes.c_bool),
            ("no_extract", ctypes.c_bool),
        ]

    info = Info()
    ctypes.CDLL(so, mode=os.RTLD_LAZY).retro_get_system_info(ctypes.byref(info))
    return info.name.decode()


def rule(core, system):
    for pattern, buttons in RULES:
        if re.fullmatch(pattern, core) or re.fullmatch(pattern, system):
            return buttons
    return None


def find_cores():
    """{settings name: core file} of the cores to change, cached per RetroDECK version."""
    version = f"{CORES.resolve()} {pathlib.Path(__file__).resolve()}"
    try:
        cache = json.loads(STATE.read_text())
        if cache["version"] == version:
            return cache["cores"]
    except (OSError, ValueError, KeyError):
        pass
    cores = {}
    for info in sorted(CORES.glob("*_libretro.info")):
        core = info.name.removesuffix("_libretro.info")
        so = info.with_suffix(".so")
        text = info.read_text(errors="replace")
        system = re.search(r'^systemname = "(.*)"', text, re.M)
        system = system[1] if system else ""
        if not so.exists() or not rule(core, system):
            continue
        # In a child process: a core may crash, hang or lack a library outside RetroDECK.
        try:
            out = subprocess.run(
                [sys.executable, __file__, "--name", so],
                capture_output=True,
                text=True,
                timeout=20,
            ).stdout
        except subprocess.TimeoutExpired:
            out = ""
        name = out.splitlines()[-1:] or re.findall(r'^corename = "(.*)"', text, re.M)
        if name:
            cores[name[0]] = [core, system]
    STATE.parent.mkdir(parents=True, exist_ok=True)
    STATE.write_text(json.dumps({"version": version, "cores": cores}, indent=1))
    return cores


def remap(f, buttons):
    keys = {
        f"input_player{player}_btn_{button}": target
        for player in range(1, 5)
        for button, target in buttons.items()
    }
    lines = f.read_text().splitlines() if f.exists() else []
    lines = [line for line in lines if line.split(" = ")[0] not in keys]
    lines += [f'{key} = "{target}"' for key, target in keys.items()]
    write(f, "\n".join(lines) + "\n")


def retroarch():
    remaps = CONFIG / "retroarch/config/remaps"
    for name, (core, system) in find_cores().items():
        buttons = rule(core, system)
        remap(remaps / name / f"{name}.rmp", buttons)
        if buttons == SEGA and core != "opera":
            for folder in NUMBERED:
                remap(remaps / name / f"{folder}.rmp", PLAIN)


def relabel(text, pattern):
    """Give the buttons `pattern` finds (name, number) SDL's A, B, X, Y order: 0, 1, 2, 3.

    Left alone unless they are those four: anything else is another pad or a custom map.
    """
    found = {m["name"].lower(): m["number"] for m in re.finditer(pattern, text)}
    if sorted(found.values()) != ["0", "1", "2", "3"] or len(found) != 4:
        return text
    order = dict(zip(sorted(found), "0123"))

    def new(m):
        start = m.start("number") - m.start()
        end = m.end("number") - m.start()
        return m[0][:start] + order[m["name"].lower()] + m[0][end:]

    return re.sub(pattern, new, text)


def melonds():
    f = CONFIG / "melonDS/melonDS.toml"
    if f.exists():
        parts = re.split(r"(?m)^(?=\[)", f.read_text())
        pattern = r"(?m)^(?P<name>[ABXY]) = +(?P<number>\d+)$"
        write(
            f,
            "".join(
                relabel(p, pattern) if re.match(r"\[Instance\d+\.Joystick\]", p) else p
                for p in parts
            ),
        )


def cemu():
    # 1 to 4 are A, B, X, Y on the GamePad and the Pro Controller, not on a Wii Remote.
    pattern = r"<mapping>(?P<name>[1-4])</mapping>\s*<button>(?P<number>\d+)</button>"
    for f in (CONFIG / "Cemu/controllerProfiles").glob("*.xml"):
        text = f.read_text()
        if re.search(r"<type>Wii U (GamePad|Pro Controller)</type>", text):
            parts = re.split(r"(?=<controller>)", text)
            write(
                f,
                "".join(
                    relabel(p, pattern) if "<api>SDLController</api>" in p else p
                    for p in parts
                ),
            )


def azahar():
    f = CONFIG / "azahar-emu/qt-config.ini"
    if f.exists():
        text = f.read_text()
        for n in sorted(set(re.findall(r"^profiles\\(\d+)\\button_a=", text, re.M))):
            text = relabel(
                text,
                rf'(?m)^profiles\\{n}\\button_(?P<name>[abxy])="button:(?P<number>\d+),engine:sdl',
            )
        write(f, text)


def main():
    for process, fix in {
        "retroarch": retroarch,
        "melonds": melonds,
        "cemu": cemu,
        "azahar": azahar,
    }.items():
        if running(process):
            print(process, "running: skipped")
        else:
            fix()


if __name__ == "__main__":
    if sys.argv[1:2] == ["--name"]:
        print(library_name(sys.argv[2]))
    elif CONFIG.exists():
        main()
