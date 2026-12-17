"""Ask Decky Loader's backend to update itself when a newer stable release exists.

Decky's updater runs inside its root service; it is reached over the backend's local
WebSocket API (localhost:1337, token from /auth/token), the same calls its settings
page makes. Opening that socket takes it over from Steam's UI until the restart, so
it is opened only when an update is due.
"""

import asyncio
import json
import os
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

import aiohttp

REPO = "SteamDeckHomebrew/decky-loader"
BACKEND = "http://127.0.0.1:1337"
VERSION_FILE = Path.home() / "homebrew/services/.loader.version"
CALL, REPLY, ERROR = 0, 1, -1


def log(msg):
    print(msg, flush=True)


def succeeds(*cmd):
    return subprocess.run(cmd, capture_output=True).returncode == 0


def game_running():
    return succeeds(os.environ.get("PGREP", "pgrep"), "-f", "reaper SteamLaunch")


def loader_active():
    return succeeds("/usr/bin/systemctl", "is-active", "--quiet", "plugin_loader")


def installed():
    try:
        return VERSION_FILE.read_text().strip()
    except FileNotFoundError:
        return None


def latest():
    req = urllib.request.Request(
        f"https://api.github.com/repos/{REPO}/releases/latest",
        headers={"Accept": "application/vnd.github+json"},
    )
    with urllib.request.urlopen(req, timeout=30) as res:
        tag = json.load(res)["tag_name"]
    if not tag.startswith("v") or "-pre" in tag:
        sys.exit(f"unexpected latest tag: {tag}")
    return tag


async def call(ws, call_id, route, timeout):
    await ws.send_json({"type": CALL, "id": call_id, "route": route, "args": []})
    async with asyncio.timeout(timeout):
        async for msg in ws:
            if msg.type != aiohttp.WSMsgType.TEXT:
                break
            data = msg.json()
            if data.get("id") != call_id:
                continue
            if data["type"] == ERROR:
                raise RuntimeError(f"{route}: {data['error']}")
            return data.get("result")
    # The backend restarts at the end of an update and may drop the socket first.
    return None


async def run_update(want):
    async with aiohttp.ClientSession() as http:
        async with http.get(f"{BACKEND}/auth/token") as res:
            token = await res.text()
        async with http.ws_connect(f"{BACKEND}/ws", params={"auth": token}) as ws:
            info = await call(ws, 1, "updater/check_for_updates", 60)
            remote = ((info or {}).get("remote") or {}).get("tag_name")
            if remote != want:
                sys.exit(f"Decky's updater sees {remote}, GitHub says {want}")
            log(f"updating Decky {info['current']} -> {remote}")
            await call(ws, 2, "updater/do_update", 600)


def main():
    if not loader_active():
        sys.exit("plugin_loader is not running: reinstall Decky (see README)")
    have, want = installed(), latest()
    if have == want:
        return
    if game_running():
        log(f"Decky {want} available, a game is running: next time")
        return
    asyncio.run(run_update(want))
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        time.sleep(5)
        if installed() == want and loader_active():
            log(f"Decky {want} installed")
            return
    sys.exit(f"Decky still at {installed()} after the update")


main()
