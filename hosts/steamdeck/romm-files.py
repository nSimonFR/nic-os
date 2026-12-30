"""Copies what is kept next to each game in RomM, besides the ROM, to this machine's emulators.

RomM, in the game's folder:
  cheats/<RetroArch core>/<rom>.cht, cheats/dolphin/<game ID>.ini
  mod/dolphin/<3-letter game ID>.zip   HD textures, once the game is on this machine
  mod/retroarch/<core>/<rom>.opt       first core options for one game
"""

import json
import re
import shutil
import sys
import tempfile
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

APP = Path.home() / ".var/app/net.retrodeck.retrodeck"
ROMS = Path.home() / "retrodeck/roms"
TEXTURES = Path.home() / "retrodeck/texture_packs/Dolphin/Textures"
GAME_SETTINGS = APP / "data/dolphin-emu/GameSettings"


def write(path, text):
    if not path.exists() or path.read_text() != text:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        print("romm-files: updated", path)


def install_cheat(core, name, text):
    if core == "dolphin":
        path = GAME_SETTINGS / name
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


def on_this_machine(rom, files):
    """A download keeps the game file's name, but its folder can be renamed."""
    names = {f["file_name"] for f in files if f["category"] in ("game", None)}
    folder = ROMS / rom["platform_fs_slug"]
    return any(path.name in names and path.is_file() for path in folder.rglob("*"))


def unpack(archive, game, target):
    """Everything below the pack's <game>/ folder, wherever the archive has it."""
    with zipfile.ZipFile(archive) as pack:
        for member in pack.infolist():
            parts = member.filename.split("/")
            if member.is_dir() or game not in parts[:-1]:
                continue
            inside = parts[parts.index(game) + 1 :]
            if ".." in inside:
                raise ValueError(f"{member.filename} leaves the pack's folder")
            path = target.joinpath(*inside)
            path.parent.mkdir(parents=True, exist_ok=True)
            with pack.open(member) as source, path.open("wb") as out:
                shutil.copyfileobj(source, out)
    if not target.exists():
        raise ValueError(f"no {game}/ folder in the pack")


def install_textures(file, download):
    game = file["file_name"].removesuffix(".zip")
    target = TEXTURES / game
    stamp = target / ".romm"
    version = f"{file['file_size_bytes']} {file['sha1_hash']}\n"
    if target.exists() and (not stamp.exists() or stamp.read_text() == version):
        return  # up to date, or put there by hand
    TEXTURES.mkdir(parents=True, exist_ok=True)
    # Beside Textures, not in it: Dolphin must never see half a pack.
    with tempfile.TemporaryDirectory(prefix=".romm-", dir=TEXTURES.parent) as work:
        archive, new = Path(work, "pack.zip"), Path(work, game)
        with archive.open("wb") as out:
            download(file, out)
        unpack(archive, game, new)
        (new / ".romm").write_text(version)
        if target.exists():
            target.rename(Path(work, "old"))
        new.rename(target)
    settings = GAME_SETTINGS / f"{game}.ini"
    if not settings.exists():
        write(settings, "[Video_Settings]\nHiresTextures = True\n")
    print("romm-files: textures in", target)


def main(config_dir):
    # Any account's sign-in will do: what is copied here is shared by all of them.
    for path in sorted(Path(config_dir).glob("*/settings.json")):
        settings = json.loads(path.read_text())
        if settings.get("romm_api_token"):
            break
    else:
        print("romm-files: no account is signed in to RomM")
        return 0

    def request(path):
        headers = {"Authorization": f"Bearer {settings['romm_api_token']}"}
        url = settings["romm_url"] + path
        return urllib.request.urlopen(
            urllib.request.Request(url, headers=headers), timeout=60
        )

    def get(path):
        with request(path) as answer:
            return answer.read().decode()

    def content(file):
        name = urllib.parse.quote(file["file_name"])
        return f"/api/roms/{file['id']}/files/content/{name}"

    def download(file, out):
        with request(content(file)) as answer:
            shutil.copyfileobj(answer, out)

    failed = 0
    for rom in json.loads(get("/api/roms?limit=1000"))["items"]:
        files = json.loads(get(f"/api/roms/{rom['id']}"))["files"]
        for file in files:
            name = file["file_name"]
            folder = Path(file["file_path"])
            try:
                if file["category"] == "cheat":
                    install_cheat(folder.name, name, get(content(file)))
                elif file["category"] != "mod":
                    continue
                elif folder.parent.name == "retroarch" and name.endswith(".opt"):
                    # RetroArch saves the player's own changes in this file.
                    path = APP / "config/retroarch/config" / folder.name / name
                    if not path.exists():
                        write(path, get(content(file)))
                elif (
                    folder.name == "dolphin"
                    and re.fullmatch(r"[A-Z0-9]{3}\.zip", name)
                    and on_this_machine(rom, files)
                ):
                    install_textures(file, download)
            except (OSError, ValueError, zipfile.BadZipFile) as error:
                failed = 1
                print(f"romm-files: {name}: {error}", file=sys.stderr)
    return failed


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
