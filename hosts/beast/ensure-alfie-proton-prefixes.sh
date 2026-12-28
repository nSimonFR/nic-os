#!/usr/bin/env bash
# Give alfie her own Proton prefix for every game on the shared NTFS Steam library.
#
# /mnt/games/SteamLibrary is ntfs3 mounted uid=1000, so each prefix under
# steamapps/compatdata looks owned by nsimon, and Wine refuses a prefix "not owned by
# you": every Proton game died at launch for alfie (uid 1001). A per-game launch option
# points STEAM_COMPAT_DATA_PATH into her home (ext4) instead.
#
# Launch options live in her home, not in Nix, so this oneshot re-asserts them at boot,
# before display-manager: new games and a Steam config reset are covered.
#
# Never runs while her Steam is up, backs up before writing, checks brace balance and that
# the redirect landed, and never touches a launch option that already exists.
set -uo pipefail

PREFIX_PARENT=/home/alfie/proton-prefixes
LIB=/mnt/games/SteamLibrary/steamapps

mkdir -p "$PREFIX_PARENT" 2>/dev/null || true

# Never race Steam's own writes to localconfig.vdf.
if pgrep -u alfie -x steam >/dev/null 2>&1; then
  echo "steam is running for alfie; skipping prefix redirect re-assert"
  exit 0
fi

# Appids installed on the NTFS library (these are the ones whose prefixes live on ntfs3).
mapfile -t APPS < <(printf '%s\n' "$LIB"/appmanifest_*.acf |
  sed 's#.*appmanifest_##; s#\.acf$##' | grep -E '^[0-9]+$' | sort -un)
if [ "${#APPS[@]}" -eq 0 ]; then
  echo "no appmanifests under $LIB; nothing to do"
  exit 0
fi

# Inject (or create) the LaunchOptions redirect for one appid into a working copy.
# Reads the working file, writes the patched result to stdout. Idempotent at the caller.
inject_one() {
  local app="$1" opt="$2" src="$3"
  if grep -qE "^[[:space:]]+\"$app\"[[:space:]]*$" "$src"; then
    # App block exists: add LaunchOptions right after its opening brace.
    awk -v app="$app" -v opt="$opt" '
      function indent(s){ match(s, /^\t*/); return substr(s, 1, RLENGTH) }
      BEGIN { inapps=0; armed=0; done=0 }
      {
        print $0
        s=$0; gsub(/^[ \t]+|[ \t]+$/, "", s)
        if (s == "\"apps\"") { inapps=1 }
        if (inapps && !done && s == "\"" app "\"") { armed=1; next }
        if (armed && s == "{") {
          print indent($0) "\t\"LaunchOptions\"\t\t\"" opt "\""
          armed=0; done=1
        } else if (armed) { armed=0 }
      }' "$src"
  else
    # No app block yet: create a minimal one right after the "apps" { line.
    awk -v app="$app" -v opt="$opt" '
      function indent(s){ match(s, /^\t*/); return substr(s, 1, RLENGTH) }
      BEGIN { armed=0; done=0 }
      {
        s=$0; gsub(/^[ \t]+|[ \t]+$/, "", s)
        if (!done && armed && s == "{") {
          print $0
          ind=indent($0) "\t"
          print ind "\"" app "\""
          print ind "{"
          print ind "\t\"LaunchOptions\"\t\t\"" opt "\""
          print ind "}"
          armed=0; done=1; next
        }
        print $0
        if (s == "\"apps\"") { armed=1 }
      }' "$src"
  fi
}

# Does this appid's block already carry a LaunchOptions line (custom or ours)? If so, leave
# it entirely alone — we must not clobber something alfie set deliberately.
has_launch_options() {
  local app="$1" src="$2"
  awk -v app="$app" '
    function trim(s){ gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    BEGIN { inapps=0; inblk=0; depth=0; armed=0; found=0 }
    {
      s=trim($0)
      if (s == "\"apps\"") { inapps=1 }
      if (inapps && !inblk && !armed && s == "\"" app "\"") { armed=1; next }
      if (armed && s == "{") { inblk=1; depth=1; armed=0; next }
      else if (armed) { armed=0 }
      if (inblk) {
        if (s == "{") depth++
        else if (s == "}") { depth--; if (depth==0) inblk=0 }
        if (index(s, "\"LaunchOptions\"") == 1) found=1
      }
    }
    END { print found }' "$src"
}

shopt -s nullglob
found_lc=0
for LC in /home/alfie/.local/share/Steam/userdata/*/config/localconfig.vdf; do
  found_lc=1
  work="$(mktemp)"
  cp "$LC" "$work"
  changed=0

  for APP in "${APPS[@]}"; do
    OPT="STEAM_COMPAT_DATA_PATH=${PREFIX_PARENT}/${APP} %command%"

    # Already redirected to alfie's prefix? Done.
    if grep -qF "STEAM_COMPAT_DATA_PATH=${PREFIX_PARENT}/${APP} " "$work"; then
      continue
    fi
    # Custom launch option present? Respect it.
    if [ "$(has_launch_options "$APP" "$work")" = "1" ]; then
      echo "skip $APP: existing custom LaunchOptions, leaving untouched"
      continue
    fi

    tmp="$(mktemp)"
    inject_one "$APP" "$OPT" "$work" >"$tmp"

    ob=$(tr -cd '{' <"$tmp" | wc -c)
    cb=$(tr -cd '}' <"$tmp" | wc -c)
    if [ "$ob" = "$cb" ] && grep -qF "$OPT" "$tmp"; then
      mv "$tmp" "$work"
      changed=1
      echo "redirect set: $APP"
    else
      echo "skip $APP: validation failed (braces $ob/$cb)"
      rm -f "$tmp"
    fi
  done

  if [ "$changed" = 1 ]; then
    cp -a "$LC" "$LC.bak-prefixes"
    cat "$work" >"$LC" # truncate-rewrite preserves owner/mode
    echo "patched $LC"
  else
    echo "no change needed: $LC"
  fi
  rm -f "$work"
done

[ "$found_lc" = 1 ] || echo "no alfie localconfig.vdf yet; nothing to do"
exit 0
