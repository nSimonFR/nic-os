"""Put RetroDECK ROMs in the running Steam client's library, without a restart.

nic-rom-tiles           list the ROMs that have no tile
nic-rom-tiles add       create the missing tiles
nic-rom-tiles add zelda only those whose title contains "zelda"

It talks to Steam's own debugger (localhost:8080, the one Decky uses), so it changes
the library of the Steam account that is logged in: run it once per account.
"""

import asyncio
import json
import re
import sys
from pathlib import Path

import aiohttp

DEBUGGER = "http://localhost:8080/json"
ROMS = Path.home() / "retrodeck/roms"
SYSTEMS = {
    "gc": {".rvz", ".iso", ".gcz"},
    "wii": {".rvz", ".iso", ".wbfs"},
    "gba": {".gba"},
    "gbc": {".gbc"},
    "gb": {".gb"},
}
# Launch options of every non-Steam shortcut (app_type 1<<30); null when Steam is mute.
LIST = """
const ids = appStore.allApps.filter(a => a.app_type === 1073741824).map(a => a.appid);
return await Promise.all(ids.map(id => new Promise(done => {
  let reg;
  const timer = setTimeout(() => { reg?.unregister(); done(null); }, 4000);
  reg = SteamClient.Apps.RegisterForAppDetails(id, d => {
    clearTimeout(timer);
    setTimeout(() => reg.unregister(), 0);
    done(d.strShortcutLaunchOptions ?? "");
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


def title(rom):
    """Zelda, The - Twilight (Europe) (En).iso -> The Zelda - Twilight; keeps (Disc 2)"""
    name = re.sub(r"\s*\((?!Disc )[^)]*\)", "", rom.stem).strip()
    return re.sub(r"^(.*), The( - |$)", r"The \1\2", name)


def options(rom):
    return f'run net.retrodeck.retrodeck "{rom}"'


def roms():
    for system, extensions in SYSTEMS.items():
        for rom in sorted((ROMS / system).glob("*")):
            if rom.suffix.lower() in extensions:
                yield rom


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


async def main(args):
    if args and args[0] != "add":
        sys.exit(__doc__)
    wanted = " ".join(args[1:]).lower()
    async with aiohttp.ClientSession() as http:
        async with http.get(DEBUGGER) as answer:
            pages = await answer.json(content_type=None)
        url = next(
            page["webSocketDebuggerUrl"]
            for page in pages
            if page["title"] == "SharedJSContext"
        )
        async with http.ws_connect(url, max_msg_size=0) as ws:
            tiles = await run_js(ws, LIST)
            if None in tiles:
                sys.exit("Steam did not describe every shortcut: nothing done, retry")
            for rom in roms():
                if options(rom) in tiles:
                    continue
                if wanted not in title(rom).lower():
                    continue
                if not args:
                    print(f"no tile: {title(rom)}")
                    continue
                name, launch = json.dumps(title(rom)), json.dumps(options(rom))
                script = f"const NAME = {name}, OPTIONS = {launch};{ADD}"
                appid = await run_js(ws, script)
                await asyncio.sleep(1)
                if options(rom) not in await run_js(ws, LIST):
                    sys.exit(
                        f"{title(rom)} ({appid}): Steam lost its command, remove it"
                    )
                print(f"added {appid}: {title(rom)}")


asyncio.run(main(sys.argv[1:]))
