"""Keep this machine's emulated games in step with its RomM collection.

nic-rom-sync          one pass (the timer runs it every 2 minutes)
nic-rom-sync --force  same, even when nothing changed since the last pass

A game added to the RomM collection named after this machine is downloaded and gets
a Steam tile. A game removed from it loses both. Saves are never touched, and nothing
happens while a game is running.

Tiles go through Steam's own debugger (localhost:8080, the one Decky uses), so they
change the library of the Steam account that is logged in. The other account catches
up at its next login.
"""

import asyncio
import base64
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path, PurePosixPath
from urllib.parse import quote

import aiohttp

SERVER = os.environ["ROM_SYNC_SERVER"]
MACHINE = os.environ["ROM_SYNC_MACHINE"]
DEBUGGER = os.environ.get("ROM_SYNC_DEBUGGER", "http://localhost:8080/json")
ROMS = Path.home() / "retrodeck/roms"
STEAM = Path.home() / ".local/share/Steam"
STATE = (
    Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state"))
    / "nic-rom-sync"
)
KEEP_FREE = 5 * 1024**3
TIMEOUT = aiohttp.ClientTimeout(total=None, sock_connect=15, sock_read=60)

# Every non-Steam shortcut (app_type 1<<30) with its launch options; null when Steam is mute.
LIST = """
const ids = appStore.allApps.filter(a => a.app_type === 1073741824).map(a => a.appid);
return await Promise.all(ids.map(id => new Promise(done => {
  let reg;
  const timer = setTimeout(() => { reg?.unregister(); done(null); }, 4000);
  reg = SteamClient.Apps.RegisterForAppDetails(id, d => {
    clearTimeout(timer);
    setTimeout(() => reg.unregister(), 0);
    done([id, d.strShortcutLaunchOptions ?? ""]);
  });
})));
"""
ADD = """
const id = await SteamClient.Apps.AddShortcut(NAME, "/usr/bin/flatpak", "/usr/bin", OPTIONS);
for (let i = 0; i < 50 && !appStore.GetAppOverviewByAppID(id); i++)
  await new Promise(r => setTimeout(r, 100));
SteamClient.Apps.SetShortcutName(id, NAME);
SteamClient.Apps.SetShortcutLaunchOptions(id, OPTIONS);
return id;
"""


def title(path):
    """Zelda, The - Twilight (Europe) (En).iso -> The Zelda - Twilight; keeps (Disc 2)"""
    name = re.sub(r"\s*\((?!Disc )[^)]*\)", "", PurePosixPath(path).stem).strip()
    return re.sub(r"^(.*), The( - |$)", r"The \1\2", name)


def options(path):
    return f'run net.retrodeck.retrodeck "{ROMS / path}"'


def safe(path):
    """A file two levels down, <system>/<rom>, that cannot leave the ROM folder or
    break out of the quotes of the launch options."""
    parts = PurePosixPath(path).parts
    return (
        len(parts) >= 2
        and not PurePosixPath(path).is_absolute()
        and not any(part.startswith(".") for part in parts)
        and not set(path) & set('"\\$`\n\r')
    )


def playing():
    for proc in Path("/proc").glob("[0-9]*/cmdline"):
        try:
            args = proc.read_bytes().split(b"\0")
        except OSError:
            continue
        if args[0].endswith(b"/reaper") and b"SteamLaunch" in args:
            return True
    return False


def mobile_data():
    """On a phone's hotspot a game would eat the data plan. NetworkManager does not
    recognise every hotspot; an iPhone's always has this gateway."""
    if "010A14AC" in Path("/proc/net/route").read_text():  # 172.20.10.1
        return True
    show = ["nmcli", "-t", "-f", "GENERAL.METERED", "device", "show"]
    try:
        return (
            "METERED:yes"
            in subprocess.run(show, capture_output=True, text=True, timeout=10).stdout
        )
    except (OSError, subprocess.TimeoutExpired):
        return False


def steam_account():
    """The newest login: registry.vdf keeps the previous account while offline."""
    try:
        text = (STEAM / "config/loginusers.vdf").read_text()
    except OSError:
        return ""
    logins = re.findall(
        r'"AccountName"\s+"([^"]+)".*?"[Tt]imestamp"\s+"(\d+)"', text, re.S
    )
    return max(logins, key=lambda login: int(login[1]), default=("", 0))[0]


def load(name, default):
    try:
        return json.loads((STATE / name).read_text())
    except FileNotFoundError:
        return default


def store(name, value):
    tmp = STATE / f".{name}.tmp"
    tmp.write_text(json.dumps(value, indent=1, sort_keys=True))
    tmp.replace(STATE / name)


def url(path):
    return f"{SERVER}/sync/roms/{quote(path)}"


async def download(http, rom):
    target = ROMS / rom["path"]
    if target.is_file() and target.stat().st_size == rom["size"]:
        return True
    if target.exists():
        print(f"{rom['path']}: another file has this name, left alone")
        return False
    part = target.with_name(f".{target.name}.part")
    target.parent.mkdir(parents=True, exist_ok=True)
    have = part.stat().st_size if part.exists() else 0
    if have > rom["size"]:
        part.unlink()
        have = 0
    stat = os.statvfs(target.parent)
    if stat.f_bavail * stat.f_frsize < rom["size"] - have + KEEP_FREE:
        print(f"{rom['path']}: not enough free space")
        return False
    if have < rom["size"]:
        if mobile_data():
            print(f"{rom['path']}: on a phone's hotspot, later")
            return False
        print(f"downloading {rom['path']}")
        headers = {"Range": f"bytes={have}-"} if have else {}
        async with http.get(url(rom["path"]), headers=headers) as answer:
            if answer.status not in (200, 206):
                print(f"{rom['path']}: HTTP {answer.status}")
                return False
            with part.open("ab" if answer.status == 206 else "wb") as out:
                seen = 0
                async for chunk in answer.content.iter_chunked(1 << 20):
                    out.write(chunk)
                    seen += len(chunk)
                    if seen >= 1 << 28:  # a game may have started meanwhile
                        seen = 0
                        if playing() or mobile_data():
                            print("a game or a phone's hotspot started: the rest later")
                            return False
    if part.stat().st_size != rom["size"]:
        print(f"{rom['path']}: size differs from RomM's, scan it again there")
        part.unlink()
        return False
    part.replace(target)
    return True


async def still_on_server(http, path, size):
    """The library has no backup: never delete what may be the last copy."""
    async with http.head(url(path)) as answer:
        return (
            answer.status == 200
            and int(answer.headers.get("Content-Length", -1)) == size
        )


async def run_js(ws, body):
    expression = f"(async () => {{{body}}})()"
    params = {"expression": expression, "awaitPromise": True, "returnByValue": True}
    await ws.send_json({"id": 1, "method": "Runtime.evaluate", "params": params})
    while True:
        reply = await ws.receive_json(timeout=30)
        if reply.get("id") == 1:
            result = reply["result"]
            if "exceptionDetails" in result:
                raise RuntimeError(result["exceptionDetails"])
            return result["result"].get("value")


async def set_cover(http, ws, appid, rom):
    if not rom["cover"]:
        return
    async with http.get(
        f"{SERVER}/assets/romm/resources/{quote(rom['cover'])}"
    ) as answer:
        image = await answer.read()
        if answer.status != 200:
            return
    kind = {b"\x89PNG": "png", b"\xff\xd8\xff\xe0": "jpg", b"\xff\xd8\xff\xe1": "jpg"}
    if image[:4] in kind:
        data = base64.b64encode(image).decode()
        await run_js(
            ws,
            f"await SteamClient.Apps.SetCustomArtworkForApp({appid}, '{data}', '{kind[image[:4]]}', 0);",
        )


async def tiles(http, wanted, removed):
    """Match the logged-in account's tiles; True when nothing is left to do."""
    try:
        async with http.get(DEBUGGER) as answer:
            pages = await answer.json(content_type=None)
        socket = next(
            page["webSocketDebuggerUrl"]
            for page in pages
            if page["title"] == "SharedJSContext"
        )
    except (aiohttp.ClientError, StopIteration):
        print("Steam is not running: tiles later")
        return False
    async with http.ws_connect(socket, max_msg_size=0) as ws:
        listed = await run_js(ws, LIST)
        if not listed or None in listed:
            print("Steam did not describe every shortcut: tiles later")
            return False
        present = {launch: appid for appid, launch in listed}
        for path in removed:
            appid = present.get(options(path))
            if appid and not (ROMS / path).exists():
                await run_js(ws, f"SteamClient.Apps.RemoveShortcut({appid});")
                print(f"removed tile: {title(path)}")
        for path, rom in wanted.items():
            if options(path) in present:
                continue
            name = rom["name"] or title(path)
            script = f"const NAME = {json.dumps(name)}, OPTIONS = {json.dumps(options(path))};{ADD}"
            appid = await run_js(ws, script)
            await asyncio.sleep(1)
            if [appid, options(path)] not in await run_js(ws, LIST):
                print(f"{name} ({appid}): Steam lost its command, remove that tile")
                return False
            await set_cover(http, ws, appid, rom)
            print(f"added tile: {name}")
    return True


async def main(force):
    STATE.mkdir(parents=True, exist_ok=True)
    lock = (STATE / "lock").open("w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    if playing():
        return
    async with aiohttp.ClientSession(timeout=TIMEOUT) as http:
        try:
            async with http.get(f"{SERVER}/sync/manifest.json") as answer:
                answer.raise_for_status()
                machines = await answer.json(content_type=None)
        except (aiohttp.ClientError, asyncio.TimeoutError) as error:
            print(f"RomM's list is out of reach: {error}")
            return
        # No collection for this machine is not an empty one: remove nothing.
        if MACHINE not in machines:
            print(f'no RomM collection named "{MACHINE}"')
            return
        roms = {rom["path"]: rom for rom in machines[MACHINE] if safe(rom["path"])}
        digest = hashlib.sha256(json.dumps(roms, sort_keys=True).encode()).hexdigest()
        done = load("done.json", {})
        account = steam_account()
        if done.get(account) == digest and not force:
            return

        # path -> size of the ROMs this script manages; path list of the ones it deleted.
        managed = load("managed.json", {})
        removed = set(load("removed.json", []))
        complete = True
        for path in sorted(set(managed) - set(roms)):
            file = ROMS / path
            if file.exists():
                if not await still_on_server(http, path, file.stat().st_size):
                    print(f"{path}: kept, RomM no longer has the same file")
                    del managed[path]
                    store("managed.json", managed)
                    continue
                file.unlink()
                print(f"deleted {path}")
            removed.add(path)
            store("removed.json", sorted(removed))
            del managed[path]
            store("managed.json", managed)
        ready = {}
        for path, rom in roms.items():
            if playing():
                return
            if await download(http, rom):
                ready[path] = rom
                managed[path] = rom["size"]
                removed.discard(path)
            else:
                complete = False
        store("managed.json", managed)
        store("removed.json", sorted(removed))
        if playing() or not account or steam_account() != account:
            return
        if await tiles(http, ready, sorted(removed)) and complete:
            done = load("done.json", {})
            done[account] = digest
            store("done.json", done)


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--force"]):
        sys.exit(__doc__)
    asyncio.run(main("--force" in sys.argv))
