#!/usr/bin/env python3
"""Pin the five t3code release assets in pkgs/agents.

    pin-hashes.py LINUX_TGZ DARWIN_TGZ DESKTOP_ZIP LINUX_X64_TGZ APPIMAGE

LINUX_TGZ, DESKTOP_ZIP and APPIMAGE (beast's desktop app) are the fork's
-issues release; DARWIN_TGZ and LINUX_X64_TGZ (beast's server) are upstream's
CLI archives. scripts/nix-fix-hashes.py cannot do this: the URLs
interpolate the version and the fork asset does not exist until it is built.
"""

import base64
import hashlib
import pathlib
import re
import sys


def sri(path: str) -> str:
    digest = hashlib.sha256(pathlib.Path(path).read_bytes()).digest()
    return "sha256-" + base64.b64encode(digest).decode()


def pin(path: str, key: str, asset: str) -> bool:
    file = pathlib.Path(path)
    text = file.read_text()
    new, n = re.subn(
        rf'({key} \{{\s*url = [^;]+;\s*hash = ")[^"]+(")',
        lambda m: m.group(1) + sri(asset) + m.group(2),
        text,
        count=1,
    )
    if n != 1:
        sys.exit(f"{path}: no `{key}` block with a hash")
    file.write_text(new)
    return new != text


linux, darwin, desktop, linux_x64, appimage = sys.argv[1:6]
changed = [
    pin("pkgs/agents/t3code.nix", "linux-arm64 =", linux),
    pin("pkgs/agents/t3code.nix", "darwin-arm64 =", darwin),
    pin("pkgs/agents/t3code.nix", "linux-x64 =", linux_x64),
    pin("pkgs/agents/t3code-desktop.nix", "darwin-arm64 =", desktop),
    pin("pkgs/agents/t3code-desktop.nix", "linux-x64 =", appimage),
]
print("pinned" if any(changed) else "already pinned")
