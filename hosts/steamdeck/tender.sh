# shellcheck shell=bash disable=SC2154
# Runs Tender on the profile of the Steam account whose saves are active, or of ACCOUNT
# where it is set (beast, one player). tender.nix sets ROMM_URL, TENDER, MIRROR and CHEATS before this file.
active="${XDG_STATE_HOME:-$HOME/.local/state}/nic-per-user-saves/active"
logins="$HOME/.local/share/Steam/config/loginusers.vdf"

# The saves link is the only place that says who plays: a profile that ran beside the
# other account's saves would move or upload them.
account=${ACCOUNT:-$(basename "$(readlink "$active")")}
case $account in
"" | *[!A-Za-z0-9_.-]*)
  echo "no active Steam account yet"
  exit 0
  ;;
esac

steam_id=$(awk -F'"' -v want="$account" '
  $2 ~ /^[0-9]+$/ { id = $2 }
  $2 == "AccountName" && $4 == want { print id; exit }' "$logins" 2>/dev/null || true)
if [ -z "$steam_id" ]; then
  echo "$account has never logged in to Steam here"
  exit 0
fi
# 64-bit id to the userdata folder's name (bash, since awk rounds such numbers).
export TENDER_STEAM_ACCOUNT=$((steam_id - 76561197960265728))

export TENDER_CONFIG_DIR="$HOME/.config/romm-tender/$account"
export TENDER_DATA_DIR="$HOME/.local/share/romm-tender/$account"
export TENDER_CACHE_DIR="$HOME/.cache/romm-tender/$account"
export TENDER_STATE_DIR="$HOME/.local/state/romm-tender/$account"

if [ ! -e "$TENDER_CONFIG_DIR/settings.json" ]; then
  umask 077
  mkdir -p "$TENDER_CONFIG_DIR"
  printf '{"version": 15, "romm_url": "%s"}\n' "$ROMM_URL" >"$TENDER_CONFIG_DIR/settings.json"
fi

# A platform one account switched on is on for all of them; Tender then adds its games as it starts.
if [ "$MIRROR" = true ]; then
  settings="$TENDER_CONFIG_DIR/settings.json"
  merged=$(jq -s --slurpfile mine "$settings" '
    (map(.enabled_platforms // {} | with_entries(select(.value == true))) | add) as $on
    | $mine[0] | .enabled_platforms = ((.enabled_platforms // {}) + $on)' \
    "$HOME"/.config/romm-tender/*/settings.json) || merged=
  if [ -n "$merged" ]; then
    (umask 077 && printf '%s\n' "$merged" >"$settings.new") && mv "$settings.new" "$settings"
  fi
fi

# In the background: offline, it must not hold Tender up.
$CHEATS "$TENDER_CONFIG_DIR/settings.json" || echo "cheats: not updated" &

echo "Tender for $account ($TENDER_STEAM_ACCOUNT)"
exec "$TENDER"
