"""Uploads the saves Tender does not sync to RomM: GameCube, Wii, PS2 memory cards.

One zip per game and machine, in the slot backup-<machine>. Its paths start at
~/retrodeck/saves: to restore, close the emulator and unzip it there. An account's own saves
go to its RomM user, shared ones to every account signed in here. RomM sleeps when idle, so
it is only called when a save changed.
"""

import hashlib
import io
import json
import socket
import subprocess
import sys
import urllib.parse
import urllib.request
import uuid
import zipfile
from pathlib import Path

SAVES = Path.home() / "retrodeck/saves"
ROMS = Path.home() / "retrodeck/roms"
STATE = Path.home() / ".local/state/nic-save-backup.json"
SLOT = f"backup-{socket.gethostname().lower()}"
EMULATORS = {"gc": "dolphin", "wii": "dolphin", "ps2": "pcsx2"}
VERSIONS = 10
# Mods that keep their saves apart, in by-user/<account>/dolphin/<folder>.
MODS = {"RMCP": "retro-rewind"}


def game_code(path):
    """The four characters that name a GameCube or Wii game's saves."""
    offset = {".rvz": 0x58, ".wia": 0x58, ".wbfs": 0x200}.get(path.suffix.lower(), 0)
    with path.open("rb") as game:
        game.seek(offset)
        code = game.read(4).decode("ascii", "replace")
    return code if code.isascii() and code.isalnum() and len(code) == 4 else None


def saves_of(system, game, account):
    """The account's own saves of this game, and the shared ones."""
    if system == "ps2":  # its two memory cards hold every game
        return sorted(SAVES.glob("ps2/pcsx2/memcards/*.ps2"))
    code = game_code(game)
    if not code:
        return []
    own = SAVES / "by-user" / account / "dolphin"
    if system == "gc":
        found = list(own.glob(f"gc/{code}*/*.gci"))
        shared = SAVES.glob(f"gc/*/*/Card ?/*-{code}-*.gci")
    else:
        title = code.encode().hex()
        folders = [own / "wii" / title]
        if code in MODS:
            folders.append(own / MODS[code])
        found = [p for folder in folders for p in folder.rglob("*") if p.is_file()]
        # A split game's data folder is a link to the active account's: not shared.
        shared = (
            file
            for data in SAVES.glob(f"wii/*/title/0001000?/{title}/data")
            if not data.is_symlink()
            for file in data.rglob("*")
            if file.is_file()
        )
    return sorted([*found, *shared])


def pack(files):
    """The zip, and a digest of what is in it (a zip's own bytes hold dates)."""
    out, digest = io.BytesIO(), hashlib.sha256()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as archive:
        for path in files:
            name, data = str(path.relative_to(SAVES)), path.read_bytes()
            digest.update(f"{name}\0{len(data)}\0".encode() + data)
            archive.writestr(
                zipfile.ZipInfo.from_file(path, name, strict_timestamps=False),
                data,
                zipfile.ZIP_DEFLATED,
            )
    return out.getvalue(), digest.hexdigest()


def romm(settings, path, body=None, kind=None):
    headers = {"Authorization": f"Bearer {settings['romm_api_token']}"}
    if kind:
        headers["Content-Type"] = kind
    request = urllib.request.Request(
        settings["romm_url"] + path, data=body, headers=headers
    )
    with urllib.request.urlopen(request, timeout=60) as answer:
        return json.load(answer)


def upload(settings, rom, system, game, data):
    query = urllib.parse.urlencode(
        {
            "rom_id": rom,
            "emulator": EMULATORS[system],
            "slot": SLOT,
            "overwrite": "true",
            "autocleanup": "true",
            "autocleanup_limit": VERSIONS,
        }
    )
    edge = uuid.uuid4().hex
    name = f"{game.stem}.zip".replace('"', "")
    head = (
        f'--{edge}\r\nContent-Disposition: form-data; name="saveFile"; filename="{name}"\r\n'
        "Content-Type: application/zip\r\n\r\n"
    )
    body = head.encode() + data + f"\r\n--{edge}--\r\n".encode()
    romm(settings, f"/api/saves?{query}", body, f"multipart/form-data; boundary={edge}")


def rom_ids(settings):
    """Local game file name -> RomM id. Tender keeps the file's name when it downloads."""
    ids = {}
    for rom in romm(settings, "/api/roms?limit=1000")["items"]:
        if rom["platform_fs_slug"] in EMULATORS:
            for file in romm(settings, f"/api/roms/{rom['id']}")["files"]:
                ids[rom["platform_fs_slug"], file["file_name"]] = rom["id"]
    return ids


def main(config_dir):
    # A save half written, or ten versions of one evening: wait for the end of the game.
    if (
        subprocess.run(
            ["pgrep", "-ix", "dolphin-emu.*|primehack.*|pcsx2.*"],
            stdout=subprocess.DEVNULL,
        ).returncode
        == 0
    ):
        return 0
    done = json.loads(STATE.read_text()) if STATE.exists() else {}
    games = [
        (system, path)
        for system in EMULATORS
        for path in sorted((ROMS / system).rglob("*"))
        if path.suffix.lower() in (".rvz", ".wia", ".wbfs", ".iso", ".gcm", ".chd")
    ]
    failed = 0
    for profile in sorted(Path(config_dir).glob("*/settings.json")):
        account, settings = profile.parent.name, json.loads(profile.read_text())
        if not settings.get("romm_api_token"):
            continue
        changed = []
        for system, game in games:
            try:
                files = saves_of(system, game, account)
                data, digest = pack(files)
            except OSError as error:
                failed = 1
                print(f"save-backup: {account}: {game.name}: {error}", file=sys.stderr)
                continue
            key = f"{account}/{system}/{game.name}"
            if files and done.get(key) != digest:
                changed.append((key, system, game, data, digest))
        if not changed:
            continue
        ids = rom_ids(settings)
        for key, system, game, data, digest in changed:
            rom = ids.get((system, game.name))
            if rom:
                upload(settings, rom, system, game, data)
            # A game RomM does not have is tried again when its save changes, not every time.
            print(f"save-backup: {key}: {'uploaded' if rom else 'not in RomM'}")
            done[key] = digest
            STATE.write_text(json.dumps(done, indent=1))
    return failed


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
