"""Shows Steam's menu over games that cannot draw it themselves.

Steam draws its menu from inside the game. A sandboxed emulator (RetroDECK) cannot load that
overlay, so the PS/Guide button opens the menu in Big Picture's window, behind the game. This
brings that window to the front, and the game back on the next press.
https://github.com/danielcopper/romm-tender/issues/2702
"""

import json
import os
import subprocess
from pathlib import Path

LOG = os.environ.get("STEAM_UI_LOG") or str(
    Path.home() / ".local/share/Steam/logs/controller_ui.txt"
)


def hyprctl(*args):
    return subprocess.run(
        ["hyprctl", *args], capture_output=True, text=True, timeout=5
    ).stdout


def windows():
    """Most recently focused first."""
    found = json.loads(hyprctl("clients", "-j"))
    return sorted(found, key=lambda w: w["focusHistoryID"])


def is_big_picture(window):
    return window["class"] == "steam" and "Big Picture" in window["title"]


def lacks_overlay(window):
    """Started by Steam, without Steam's overlay loaded."""
    proc = Path("/proc") / str(window["pid"])
    try:
        return (
            b"\0SteamOverlayGameId=" in b"\0" + (proc / "environ").read_bytes()
            and "gameoverlayrenderer" not in (proc / "maps").read_text()
        )
    except OSError:
        return False


def show(window):
    target = f'window = "address:{window["address"]}"'
    hyprctl("dispatch", f"hl.dsp.focus({{ {target} }})")
    hyprctl(
        "dispatch",
        f'hl.dsp.window.fullscreen({{ mode = "fullscreen", action = "set", {target} }})',
    )


def guide_pressed():
    found = windows()
    if not found or found[0]["focusHistoryID"] != 0:
        return
    front = found[0]
    if is_big_picture(front):
        other = next(
            (w for w in found if not is_big_picture(w) and lacks_overlay(w)), None
        )
    elif lacks_overlay(front):
        other = next((w for w in found if is_big_picture(w)), None)
    else:
        return
    if other:
        show(other)


def main():
    tail = subprocess.Popen(
        ["tail", "-n0", "-F", LOG], stdout=subprocess.PIPE, text=True, errors="replace"
    )
    for line in tail.stdout:
        if "Guide button sent to JS" in line:
            try:
                guide_pressed()
            except (OSError, ValueError, subprocess.TimeoutExpired) as error:
                print(f"window not switched: {error}", flush=True)
    raise SystemExit("tail stopped")


main()
