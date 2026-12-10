"""dock-save <deployed dock.json> [--check]: print the live Dock as hosts/nbookpro/dock.json.

dock-save > hosts/nbookpro/dock.json   (in a nic-os checkout, then commit)
dock-save --check                      exit 1 when it differs from the deployed one
"""

import json
import os
import plistlib
import re
import subprocess
import sys
from urllib.parse import unquote

SETTINGS = [
    "autohide",
    "largesize",
    "launchanim",
    "magnification",
    "minimize-to-application",
    "mru-spaces",
    "orientation",
    "show-recents",
    "tilesize",
]
ARRANGEMENT = [None, "name", "date-added", "date-modified", "date-created", "kind"]
DISPLAYAS = ["stack", "folder"]
SHOWAS = ["automatic", "fan", "grid", "list"]
HOME = os.environ["HOME"]


def path(tile):
    p = unquote(
        tile["tile-data"]["file-data"]["_CFURLString"].removeprefix("file://")
    ).rstrip("/")
    # The Nextcloud client's folder name carries the account: keep the ~/Nextcloud link.
    p = re.sub(r"/Library/CloudStorage/Nextcloud-[^/]+", "/Nextcloud", p)
    return "~" + p[len(HOME) :] if p.startswith(HOME + "/") else p


def app(t):
    kind = t.get("tile-type", "")
    if kind.endswith("spacer-tile"):
        return {"spacer": {"small": kind.startswith("small")}}
    return {"folder": path(t)} if kind == "directory-tile" else path(t)


def other(t):
    if t.get("tile-type") != "directory-tile":
        return {"file": path(t)}
    d = t["tile-data"]
    return {
        "folder": {
            "path": path(t),
            "arrangement": ARRANGEMENT[d.get("arrangement", 1)],
            "displayas": DISPLAYAS[d.get("displayas", 0)],
            "showas": SHOWAS[d.get("showas", 0)],
        }
    }


prefs = plistlib.loads(
    subprocess.run(
        ["defaults", "export", "com.apple.dock", "-"], capture_output=True, check=True
    ).stdout
)
live = {
    "settings": {
        k: int(v) if isinstance(v, float) and v.is_integer() else v
        for k in SETTINGS
        if (v := prefs.get(k)) is not None
    },
    "apps": [app(t) for t in prefs.get("persistent-apps", [])],
    "others": [other(t) for t in prefs.get("persistent-others", [])],
}
if "--check" in sys.argv:
    with open(sys.argv[1]) as f:
        sys.exit(
            0
            if live == json.load(f)
            else "warning: the Dock has changes not saved in nic-os: dock-save > hosts/nbookpro/dock.json"
        )
print(json.dumps(live, indent=2, ensure_ascii=False))
