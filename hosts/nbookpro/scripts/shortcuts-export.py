"""shortcuts-export <db> <out dir>: writes one XML plist per shortcut (name and
actions only, not icon or input types) from a Shortcuts.sqlite snapshot, in the
shape `shortcuts sign` turns back into a .shortcut file. Removes files of
deleted shortcuts; a shortcut that fails to decode keeps its previous file."""

import plistlib
import re
import sqlite3
import sys
import unicodedata
from pathlib import Path


def columns(db, table):
    return {r[1] for r in db.execute(f"PRAGMA table_info({table})")}


def key(fname):  # APFS is case-insensitive
    return unicodedata.normalize("NFC", fname).casefold()


def main(db_path, out):
    db = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    sc, acts = columns(db, "ZSHORTCUT"), columns(db, "ZSHORTCUTACTIONS")
    join = "a.ZSHORTCUT = s.Z_PK" if "ZSHORTCUT" in acts else "a.Z_PK = s.ZACTIONS"
    where = "WHERE coalesce(s.ZTOMBSTONED, 0) = 0" if "ZTOMBSTONED" in sc else ""
    rows = db.execute(
        f"SELECT s.ZNAME, a.ZDATA FROM ZSHORTCUT s "
        f"LEFT JOIN ZSHORTCUTACTIONS a ON {join} {where} ORDER BY s.Z_PK"
    ).fetchall()

    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    existing = list(out.glob("*.plist"))
    if not rows and existing:
        sys.exit("no shortcuts in the snapshot: refusing to delete the backup")
    kept, failed = set(), 0
    for name, data in rows:
        if not name:
            continue
        base = re.sub(r"[/:\x00]", "-", name).strip()[:200] or "unnamed"
        fname, n = f"{base}.plist", 2
        while key(fname) in kept:  # two shortcuts may share a name
            fname, n = f"{base} ({n}).plist", n + 1
        kept.add(key(fname))
        try:
            actions = plistlib.loads(data) if data else []
            doc = {"WFWorkflowName": name, "WFWorkflowActions": actions}
            (out / fname).write_bytes(plistlib.dumps(doc, sort_keys=True))
        except Exception as e:
            failed += 1
            print(f"skipped {name!r}: {e}", file=sys.stderr)
    for f in existing:
        if key(f.name) not in kept:
            f.unlink()
    print(f"{len(kept) - failed} shortcuts")


if __name__ == "__main__":
    main(*sys.argv[1:3])
