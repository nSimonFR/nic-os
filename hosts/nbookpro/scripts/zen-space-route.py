# Set Zen's default route for external links in every profile.
import glob
import json
import os
import sys
import lz4.block

want = sys.argv[1]
for f in glob.glob(
    os.path.expanduser(
        "~/Library/Application Support/zen/Profiles/*/zen-space-routing.jsonlz4"
    )
):
    b = open(f, "rb").read()
    if b[:8] != b"mozLz40\0":
        continue
    d = json.loads(lz4.block.decompress(b[8:]))
    if d.get("defaultRouteExternal") == want:
        continue
    d["defaultRouteExternal"] = want
    raw = json.dumps(d, separators=(",", ":")).encode()
    tmp = f + ".tmp"
    open(tmp, "wb").write(b"mozLz40\0" + lz4.block.compress(raw))
    os.replace(tmp, f)
    print("set", want, "in", os.path.basename(os.path.dirname(f)))
