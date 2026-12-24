"""Copies the cheats kept next to each game in RomM to this machine's emulators.

RomM: cheats/<RetroArch core>/<rom>.cht or cheats/dolphin/<game ID>.ini in the game's folder.
"""

import json
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path

APP = Path.home() / ".var/app/net.retrodeck.retrodeck"


def write(path, text):
    if not path.exists() or path.read_text() != text:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        print("cheats: updated", path)


def install(core, name, text):
    if core == "dolphin":
        path = APP / "data/dolphin-emu/GameSettings" / name
        # [Core] names this machine's save folder (per-user-saves.sh): keep the local one.
        core_section = re.compile(r"^\[Core\]\n(?:(?!\[).*\n?)*", re.M)
        local = core_section.search(path.read_text()) if path.exists() else None
        write(path, (local[0] if local else "") + core_section.sub("", text))
        return
    write(Path.home() / "retrodeck/cheats/retroarch" / core / name, text)
    cfg = APP / "config/retroarch/config" / core / f"{name.removesuffix('.cht')}.cfg"
    old = cfg.read_text() if cfg.exists() else ""
    if "apply_cheats_after_load" not in old:
        write(cfg, old + 'apply_cheats_after_load = "true"\n')


def main(settings_file):
    settings = json.loads(Path(settings_file).read_text())

    def get(path):
        headers = {"Authorization": f"Bearer {settings['romm_api_token']}"}
        request = urllib.request.Request(settings["romm_url"] + path, headers=headers)
        with urllib.request.urlopen(request, timeout=60) as answer:
            return answer.read().decode()

    for rom in json.loads(get("/api/roms?limit=1000"))["items"]:
        for file in json.loads(get(f"/api/roms/{rom['id']}"))["files"]:
            if file["category"] == "cheat":
                name = file["file_name"]
                url = f"/api/roms/{file['id']}/files/content/{urllib.parse.quote(name)}"
                install(Path(file["file_path"]).name, name, get(url))


if __name__ == "__main__":
    main(sys.argv[1])
