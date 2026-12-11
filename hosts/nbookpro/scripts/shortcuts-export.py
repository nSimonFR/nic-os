"""shortcuts-export <db> <out dir>: writes one XML plist per shortcut from a
Shortcuts.sqlite snapshot, in the shape `shortcuts sign` turns back into a
.shortcut file. Removes files of deleted shortcuts."""

import plistlib
import re
import sqlite3
import sys
from pathlib import Path


def columns(db, table):
    return {r[1] for r in db.execute(f"PRAGMA table_info({table})")}


def main(db_path, out):
    db = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    sc, acts = columns(db, "ZSHORTCUT"), columns(db, "ZSHORTCUTACTIONS")
    if "ZSHORTCUT" in acts:
        join = "a.ZSHORTCUT = s.Z_PK"
    else:
        join = "a.Z_PK = s.ZACTIONS"
    where = "WHERE coalesce(s.ZTOMBSTONED, 0) = 0" if "ZTOMBSTONED" in sc else ""
    rows = db.execute(
        f"SELECT s.ZNAME, a.ZDATA FROM ZSHORTCUT s "
        f"LEFT JOIN ZSHORTCUTACTIONS a ON {join} {where}"
    ).fetchall()

    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    written = set()
    for name, data in rows:
        if not name:
            continue
        actions = plistlib.loads(data) if data else []
        base = re.sub(r"[/:\x00]", "-", name).strip() or "unnamed"
        fname, n = f"{base}.plist", 2
        while fname in written:  # two shortcuts may share a name
            fname, n = f"{base} ({n}).plist", n + 1
        written.add(fname)
        doc = {"WFWorkflowName": name, "WFWorkflowActions": actions}
        (out / fname).write_bytes(plistlib.dumps(doc, sort_keys=True))
    for f in out.glob("*.plist"):
        if f.name not in written:
            f.unlink()
    print(f"{len(written)} shortcuts")


if __name__ == "__main__":
    main(*sys.argv[1:3])
