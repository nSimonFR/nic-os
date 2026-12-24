#!/usr/bin/env python3
"""
games-fetch: copy each Steam machine's game-process log into the games-to-ryot inbox.

One ssh per host streams a tar of Steam's logs/gameprocess_log.txt and every
userdata/<id>/config/shortcuts.vdf; a second reads the host's timezone (the log
stamps local time); a third greps the "Logging on [U:1:id]" lines of connection_log
(which Steam account was signed in when) into logons.txt, and its suspend / resume
lines into power.txt, both merged across runs because Steam keeps only one rotated log. A host that is off is skipped: the log keeps its sessions, so
the next run catches up. Runs as the user holding the ssh key; games-to-ryot reads
the inbox as another user.

Environment:
  GAME_HOSTS   JSON list of {"name", "label", "target", "steam_dir"}
               (steam_dir relative to the remote $HOME, e.g. .local/share/Steam or
               "Library/Application Support/Steam")
  GAME_INBOX   inbox directory (default /var/lib/games-inbox)
  SSH_KEY      identity file (optional)
"""

import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import time

from ..logs import logger
from ..secrets import env_str
from ..state import ensure_dir, save_json

log = logger("games-fetch")

DEFAULT_INBOX = "/var/lib/games-inbox"
SSH_TIMEOUT_S = 60
MAX_BYTES = 32 * 1024 * 1024
LOG_MEMBER = "logs/gameprocess_log.txt"
SHORTCUTS_RE = re.compile(r"^userdata/(\d+)/config/shortcuts\.vdf$")
SAFE_PATH_RE = re.compile(r"^[A-Za-z0-9_./ -]+$")
TZ_RE = re.compile(r"zoneinfo/(\S+)$")

REMOTE_TAR = (
    'cd "$HOME/{steam_dir}" && tar -cf - {log} '
    "$(ls userdata/*/config/shortcuts.vdf 2>/dev/null)"
)
REMOTE_CONNECTIONS = (
    'cd "$HOME/{steam_dir}/logs" && cat connection_log.previous.txt '
    "connection_log.txt 2>/dev/null | grep -aE "
    '"Logging on \\[U:1:|OnSystemPowerState(Suspend|Resume)"; true'
)
LOGON_RE = re.compile(
    r"^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] .*?Logging on \[U:1:(\d+)\]"
)
STORED_RE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (\d+)$")
POWER_RE = re.compile(
    r"^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] .*?OnSystemPowerState(Suspend|Resume)"
)


def ssh(host, command, key=""):
    argv = [
        "ssh",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=10",
        "-o", "IdentitiesOnly=yes",
        "-o", "StrictHostKeyChecking=accept-new",
    ]  # fmt: skip
    if key:
        argv += ["-i", key]
    argv += [host["target"], command]
    return subprocess.run(
        argv, capture_output=True, timeout=SSH_TIMEOUT_S, check=True
    ).stdout


def read_members(blob):
    """{member name: bytes} for the files this tool expects; anything else in the
    stream is ignored, never extracted to disk."""
    files = {}
    with tarfile.open(fileobj=io.BytesIO(blob)) as tar:
        for m in tar:
            if (
                m.isfile()
                and m.size <= MAX_BYTES
                and (m.name == LOG_MEMBER or SHORTCUTS_RE.match(m.name))
            ):
                files[m.name] = tar.extractfile(m).read()
    return files


def host_tz(host, key):
    try:
        out = ssh(host, "readlink /etc/localtime", key).decode().strip()
    except (OSError, subprocess.SubprocessError):
        return ""
    m = TZ_RE.search(out)
    return m.group(1) if m else ""


def merge_logons(old, raw):
    """logons.txt text from the stored one and fresh connection_log lines: one
    "<local time> <account id>" line per change of signed-in account."""
    pairs = set()
    for line in old.splitlines():
        if m := STORED_RE.match(line):
            pairs.add((m.group(1), m.group(2)))
    for line in raw.splitlines():
        if m := LOGON_RE.match(line):
            pairs.add((m.group(1), m.group(2)))
    out, last = [], None
    for t, acct in sorted(pairs):
        if acct != last:
            out.append(f"{t} {acct}")
            last = acct
    return "\n".join(out) + "\n" if out else ""


def merge_power(old, raw):
    """power.txt text from the stored one and fresh connection_log lines: one
    "<local time> Suspend|Resume" line per event."""
    events = set(old.splitlines())
    for line in raw.splitlines():
        if m := POWER_RE.match(line):
            events.add(f"{m.group(1)} {m.group(2)}")
    return "\n".join(sorted(events)) + "\n" if events else ""


def store_merged(d, name, merge, raw):
    path = os.path.join(d, name)
    try:
        with open(path) as f:
            old = f.read()
    except OSError:
        old = ""
    text = merge(old, raw)
    if text:
        with open(path + ".tmp", "w") as f:
            f.write(text)
        os.replace(path + ".tmp", path)


def store(inbox, host, files, tz, connections=""):
    d = os.path.join(inbox, host["name"])
    ensure_dir(d)
    store_merged(d, "logons.txt", merge_logons, connections)
    store_merged(d, "power.txt", merge_power, connections)
    for name in os.listdir(d):
        if name.startswith("shortcuts-"):
            os.remove(os.path.join(d, name))
    for name, data in files.items():
        m = SHORTCUTS_RE.match(name)
        out = (
            "gameprocess_log.txt"
            if name == LOG_MEMBER
            else f"shortcuts-{m.group(1)}.vdf"
        )
        path = os.path.join(d, out)
        with open(path + ".tmp", "wb") as f:
            f.write(data)
        os.replace(path + ".tmp", path)
    save_json(
        os.path.join(d, "meta.json"),
        {
            "label": host.get("label") or host["name"],
            "tz": tz,
            "fetched": int(time.time()),
        },
    )
    os.chmod(d, 0o750)


def host_connections(host, key):
    """Raw "Logging on" and suspend / resume lines of the host's connection logs, "" if unreadable."""
    command = REMOTE_CONNECTIONS.format(steam_dir=host["steam_dir"])
    try:
        return ssh(host, command, key).decode(errors="replace")
    except (OSError, subprocess.SubprocessError):
        return ""


def fetch_host(host, inbox, key):
    if not SAFE_PATH_RE.match(host["steam_dir"]):
        log(f"{host['name']}: unsafe steam_dir {host['steam_dir']!r}")
        return False
    command = REMOTE_TAR.format(steam_dir=host["steam_dir"], log=LOG_MEMBER)
    try:
        files = read_members(ssh(host, command, key))
    except (OSError, subprocess.SubprocessError, tarfile.TarError) as e:
        log(
            f"{host['name']}: unreachable or no Steam log ({type(e).__name__}); skipped"
        )
        return False
    if LOG_MEMBER not in files:
        log(f"{host['name']}: no {LOG_MEMBER}")
        return False
    store(inbox, host, files, host_tz(host, key), host_connections(host, key))
    log(f"{host['name']}: {len(files)} files fetched")
    return True


def main(env=None):
    inbox = env_str("GAME_INBOX", DEFAULT_INBOX, env)
    key = env_str("SSH_KEY", "", env)
    hosts = json.loads(env_str("GAME_HOSTS", "[]", env))
    if not shutil.which("ssh"):
        log("FATAL: no ssh in PATH")
        return 1
    ensure_dir(inbox)
    for host in hosts:
        fetch_host(host, inbox, key)
    return 0  # a host being off is normal, not a unit failure


if __name__ == "__main__":
    sys.exit(main(os.environ))
