#!/usr/bin/env bash
# Repack upstream's x86_64 AppImage with the fork's server into out/.
#   build-appimage.sh SERVER_DIST_DIR
# Needs VERSION, GH_TOKEN, unsquashfs/mksquashfs (squashfs-tools) and node.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
dist=$(realpath "$1")

mkdir -p out dl-appimage
gh release download "v$VERSION" --repo pingdotgg/t3code \
  --pattern T3-Code-x86_64.AppImage --dir dl-appimage
(cd "$here" && npm install --no-audit --no-fund --no-package-lock)
result="out/T3-Code-$VERSION-issues-x86_64.AppImage"
node "$here/repack-appimage.mjs" dl-appimage/T3-Code-x86_64.AppImage "$dist" "$result"
rm -r dl-appimage
