#!/usr/bin/env bash
# Builds the handheld T3 web app from the exact commit that was read, into t3-handheld.tar.zst here.
# Run on a machine with Nix and ~3 GB free (beast), then unpack it on the Deck:
#   mkdir -p ~/.local/share/t3-handheld && tar --zstd -xf t3-handheld.tar.zst -C ~/.local/share/t3-handheld
# The commit must be based on the T3 version our servers run (pkgs/agents/t3code.nix). Before moving it, read `git diff <upstream base> <commit>`.
set -euo pipefail
commit=c38a75932d1798e21e5b260d4e1d96e9bd5d297f # T3 0.1.17, v0.1.17-handheld.3
out=$PWD/t3-handheld.tar.zst
src=${XDG_CACHE_HOME:-$HOME/.cache}/t3-handheld-src
[ -d "$src/.git" ] || git init -q "$src"
cd "$src"
git fetch -q --depth 1 https://github.com/ItsLimitlezz/t3code-Game.git "$commit"
git checkout -qf "$commit"
PATH=$(nix build --no-link --print-out-paths nixpkgs#nodejs_26 | tail -1)/bin:$(nix build --no-link --print-out-paths nixpkgs#pnpm | tail -1)/bin:$PATH
# Its clock shows UTC: the minute it formats carries no zone.
# shellcheck disable=SC2016 # JavaScript, not shell variables
{
  sed -i 's/formatShortTimestamp(now, timestampFormat)/formatShortTimestamp(`${now}Z`, timestampFormat)/' apps/web/src/handheld/HandheldShell.tsx
  grep -q '`${now}Z`' apps/web/src/handheld/HandheldShell.tsx
}
# Brave hides the screen size it recognises a Deck by, so its hints said LB/RB, not L1/R1.
sed -i 's/^const SHOULDER_LABELS = isSteamDeck$/const SHOULDER_LABELS = \/Linux\/.test(navigator.userAgent)/' apps/web/src/handheld/PadGlyph.tsx
grep -q '^const SHOULDER_LABELS = /Linux/' apps/web/src/handheld/PadGlyph.tsx
# No package scripts: the web build needs none.
pnpm install --frozen-lockfile --ignore-scripts --filter "@t3tools/web..."
cd apps/web
rm -rf dist
# "Hosted" mode: the app has no server of its own and connects to the paired ones.
VITE_HOSTED_APP_URL=http://localhost:3790 VITE_HOSTED_APP_CHANNEL=latest ./node_modules/.bin/vp build
cp ../../LICENSE dist/
tar --exclude='*.map' -C dist -cf - . | zstd -qf -T0 -6 -o "$out"
sha256sum "$out"
