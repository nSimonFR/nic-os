# shellcheck shell=bash disable=SC2154
# Gives each Steam account its own saves for the games listed in per-user-saves.nix,
# which sets ACCOUNTS, RETROARCH, GAMECUBE and WII before this file.
# Saves live in ~/retrodeck/saves/by-user/<account>/;
# emulators reach them through $active, a link to the logged-in account's folder.
by_user="$HOME/retrodeck/saves/by-user"
state="${XDG_STATE_HOME:-$HOME/.local/state}/nic-per-user-saves"
active="$state/active"
app="$HOME/.var/app/net.retrodeck.retrodeck"
retroarch_cfg="$app/config/retroarch/config"
dolphin="$app/data/dolphin-emu"

login_files=("$HOME/.local/share/Steam/config/loginusers.vdf" "$HOME/.steam/registry.vdf")
login_stamp() { stat -c %Y.%y "${login_files[@]}" 2>/dev/null; }

# Newest login in loginusers.vdf: written at offline logins too, while registry.vdf's
# AutoLoginUser keeps the previous account until Steam goes online.
newest_login() {
  awk -F'"' '
    $2 == "AccountName" { name = $4 }
    $2 == "timestamp" && name != "" && $4 + 0 > best { best = $4 + 0; newest = name }
    $0 ~ /^[[:space:]]*}/ { name = "" }
    END { print newest }' "${login_files[0]}" 2>/dev/null || true
}

tender_unit() {
  if /usr/bin/systemctl --user cat nic-tender.service >/dev/null 2>&1; then
    /usr/bin/systemctl --user "$@" nic-tender.service
  fi
}

# Someone else is logging in: take the previous account's Tender away before Steam's
# interface is up, not after the wait below.
first=$(newest_login)
if [ -n "$first" ] && [ -e "$active" ] && [ "$(readlink "$active")" != "$by_user/$first" ]; then
  tender_unit stop
fi

# Steam rewrites its login files for several seconds at a login, and the file that names
# the new account is written last, often while this unit still runs (systemd drops that
# trigger): reading at the first change kept the previous account's saves loaded.
# Wait until both files have been quiet for 4 s.
stamp=$(login_stamp)
quiet=0
while [ "$quiet" -lt 4 ]; do
  sleep 1
  now=$(login_stamp)
  if [ "$now" = "$stamp" ]; then quiet=$((quiet + 1)); else quiet=0 stamp=$now; fi
done

account=$(newest_login)
if [ -z "$account" ]; then
  account=$(sed -n 's/^[[:space:]]*"AutoLoginUser"[[:space:]]*"\([A-Za-z0-9_.-]*\)".*/\1/p' \
    "$HOME/.steam/registry.vdf" 2>/dev/null | head -n 1)
fi
case $account in *[!A-Za-z0-9_.-]*) account= ;; esac
account=${account:-${ACCOUNTS[0]}}

wii_hex() { printf '%s' "${1:0:4}" | od -An -tx1 | tr -d ' \n'; }

make_dirs() {
  local dir=$1 id
  mkdir -p "$dir/retroarch/saves" "$dir/retroarch/states"
  for id in "${GAMECUBE[@]}"; do mkdir -p "$dir/dolphin/gc/$id"; done
  for id in "${WII[@]}"; do mkdir -p "$dir/dolphin/wii/$(wii_hex "$id")"; done
}

# Copies shared saves made before the split to every account, once.
adopt() {
  local name=$1 a
  shift
  if [ -e "$by_user/.adopted/$name" ]; then return; fi
  for a in "${ACCOUNTS[@]}"; do
    "$@" "$by_user/$a"
  done
  mkdir -p "$by_user/.adopted"
  touch "$by_user/.adopted/$name"
}

copy_retroarch() {
  local rom=$1 dest=$2 f
  for f in "$HOME"/retrodeck/saves/*/"$rom.srm" "$HOME"/retrodeck/states/*/"$rom".state*; do
    # A stale auto state would roll the copied in-game save back on load.
    case $f in *.state.auto | *.state.auto.png) continue ;; esac
    [ -f "$f" ] || continue
    case $f in
    *.srm) cp -n "$f" "$dest/retroarch/saves/" ;;
    *) cp -n "$f" "$dest/retroarch/states/" ;;
    esac
  done
}

copy_gci() {
  local id=$1 dest=$2 f
  for f in "$dolphin"/GC/*/"Card A"/*-"${id:0:4}"-*.gci; do
    if [ -f "$f" ]; then cp -n "$f" "$dest/dolphin/gc/$id/"; fi
  done
}

copy_wii() {
  local src=$1 dest=$2
  if [ -z "$(ls -A "$dest")" ]; then cp -a "$src/." "$dest/"; fi
}

# key = "value" lines (RetroArch .cfg, Dolphin game .ini under [Core]).
set_key() {
  local file=$1 key=$2 value=$3 header=$4
  mkdir -p "$(dirname "$file")"
  if grep -q "^$key = " "$file" 2>/dev/null; then
    sed -i "s|^$key = .*|$key = $value|" "$file"
  else
    printf '%s%s = %s\n' "$header" "$key" "$value" >>"$file"
  fi
}

for a in "${ACCOUNTS[@]}" "$account"; do make_dirs "$by_user/$a"; done

mkdir -p "$state"
if [ "$(readlink "$active")" != "$by_user/$account" ]; then
  # Tender follows a save folder that moves by moving the saves: it must never see the
  # link change. If it does not stop, the switch fails here and the link stays.
  tender_unit stop
  ln -sfn "$by_user/$account" "$active.tmp"
  mv -Tf "$active.tmp" "$active"
  echo "saves now follow Steam account $account"
fi

# RetroDECK's first start wipes its emulators' settings: wire them once it is done (the
# path unit watches this file, which it writes last).
if [ ! -e "$app/config/retrodeck/.lock" ]; then
  echo "RetroDECK is not set up yet: setup skipped"
  tender_unit --no-block start
  exit 0
fi

# Wiring a game's saves while its emulator runs would pull them from under it.
if pgrep -x retroarch >/dev/null; then
  echo "RetroArch running: setup skipped"
else
  # Every other RetroArch game: one save per account too, sorted by ROM folder as
  # RetroDECK does. Games added from RomM land here without touching the list.
  set_key "$app/config/retroarch/retroarch.cfg" savefile_directory "\"$active/retroarch/saves\"" ""
  set_key "$app/config/retroarch/retroarch.cfg" savestate_directory "\"$active/retroarch/states\"" ""
  for entry in "${RETROARCH[@]}"; do
    core=${entry%%/*} rom=${entry#*/}
    adopt "retroarch-$rom" copy_retroarch "$rom"
    cfg="$retroarch_cfg/$core/$rom.cfg"
    set_key "$cfg" savefile_directory "\"$active/retroarch/saves\"" ""
    set_key "$cfg" savestate_directory "\"$active/retroarch/states\"" ""
    # RetroDECK sorts saves by ROM folder, which would be appended to those two.
    set_key "$cfg" sort_savefiles_by_content_enable '"false"' ""
    set_key "$cfg" sort_savestates_by_content_enable '"false"' ""
  done
fi

if pgrep -x dolphin-emu >/dev/null; then
  echo "Dolphin running: setup skipped"
else
  for id in "${GAMECUBE[@]}"; do
    adopt "gc-$id" copy_gci "$id"
    set_key "$dolphin/GameSettings/$id.ini" GCIFolderAPathOverride "$active/dolphin/gc/$id" $'[Core]\n'
  done
  for id in "${WII[@]}"; do
    hex=$(wii_hex "$id")
    live="$dolphin/Wii/title/00010000/$hex/data"
    if [ -d "$live" ] && [ ! -L "$live" ]; then
      adopt "wii-$id" copy_wii "$live"
      mkdir -p "$by_user/.pre-split"
      mv "$live" "$by_user/.pre-split/wii-$id"
    fi
    mkdir -p "$(dirname "$live")"
    ln -sfn "$active/dolphin/wii/$hex" "$live"
  done
fi

tender_unit --no-block start
