# shellcheck shell=bash
# Trade Pokémon Emerald with the Steam Deck over netplay: gpSP's emulated Wireless
# Adapter (Union Room) links this Mac's RetroArch to the Deck's, each with its own save.
# Usage: emerald-trade [push]   (push = only send the local save back to the Deck)
# README: hosts/steamdeck/README.md, "Pokémon trades".
set -euo pipefail
deck=${EMERALD_DECK:-steamdeck}
account=${EMERALD_ACCOUNT:-wycer} # Deck Steam account whose save is played here
game="Pokemon - Emerald"
remote_save="Emulation/saves/by-user/$account/retroarch/saves/$game.srm"
remote_rom="Emulation/roms/gba/$game.gba"
rom_md5=605b89b67018abcea91e693a4dd25be3
# scp (SFTP) takes remote paths verbatim: no quotes inside them.

work="$HOME/Games/emerald-trade"
save="$work/saves/$game.srm"
ra=/Applications/RetroArch.app/Contents/MacOS/RetroArch
core="$HOME/Library/Application Support/RetroArch/cores/gpsp_libretro.dylib"
core_url=https://buildbot.libretro.com/nightly/apple/osx/arm64/latest/gpsp_libretro.dylib.zip

mkdir -p "$work/saves" "$work/states" "$work/backup"

ssh -o ConnectTimeout=8 "$deck" true || {
  echo "the Deck ($deck) does not answer: wake it up, then retry" >&2
  exit 1
}

push() {
  if cmp -s "$save" "$work/pulled.srm"; then
    echo "save unchanged: nothing to send"
    return
  fi
  # The Deck must not be running this account's game: RetroArch would write its copy back.
  # shellcheck disable=SC2016,SC2029
  if ssh "$deck" "pgrep -x retroarch >/dev/null && [ \"\$(readlink ~/.local/state/nic-per-user-saves/active)\" = \"\$HOME/Emulation/saves/by-user/$account\" ]"; then
    echo "RetroArch is running on the Deck with $account's saves: quit it, then run: emerald-trade push" >&2
    exit 1
  fi
  # shellcheck disable=SC2029
  ssh "$deck" "cp -p \"$remote_save\" \"$remote_save.bak-trade-$(date +%Y%m%d-%H%M%S)\""
  scp -q "$save" "$deck:$remote_save"
  cp -p "$save" "$work/pulled.srm"
  echo "save sent to the Deck ($account)"
}

if [ "${1:-}" = push ]; then
  push
  exit
fi

[ -x "$ra" ] || {
  echo "RetroArch is missing (homebrew cask retroarch-metal)" >&2
  exit 1
}

if [ ! -f "$core" ]; then
  echo "downloading the gpSP core"
  mkdir -p "$(dirname "$core")"
  curl -fsSL "$core_url" -o "$work/gpsp.zip"
  unzip -o -q "$work/gpsp.zip" -d "$(dirname "$core")"
  rm "$work/gpsp.zip"
fi

rom="$work/$game.gba"
if [ ! -f "$rom" ]; then
  scp -q "$deck:$remote_rom" "$rom"
fi
[ "$(md5 -q "$rom")" = "$rom_md5" ] || {
  echo "$rom is not the vanilla Emerald dump" >&2
  exit 1
}

if [ -f "$save" ] && ! cmp -s "$save" "$work/pulled.srm" 2>/dev/null; then
  echo "$save was changed and never sent: run 'emerald-trade push' first" >&2
  exit 1
fi
scp -q "$deck:$remote_save" "$save"
cp -p "$save" "$work/pulled.srm"
cp -p "$save" "$work/backup/$(date +%Y%m%d-%H%M%S).srm"

# Kept apart from any other RetroArch setup: own save dirs, no auto states (an mGBA
# state is not a gpSP one), the link mode the Deck uses too. RetroArch writes appended
# keys into its main config on exit: config_save_on_exit off keeps them out.
cat >"$work/trade.cfg" <<EOF
config_save_on_exit = "false"
savefile_directory = "$work/saves"
savestate_directory = "$work/states"
savestate_auto_load = "false"
savestate_auto_save = "false"
sort_savefiles_enable = "false"
sort_savefiles_by_content_enable = "false"
game_specific_options = "false"
core_options_path = "$work/core-options.cfg"
EOF
echo 'gpsp_serial = "rfu"' >"$work/core-options.cfg"

echo "connecting to $deck: on the Deck, start 'Pokemon - Emerald (trade)' first"
"$ra" --appendconfig "$work/trade.cfg" -L "$core" --connect "$deck" --nick Nico "$rom" || true

push
