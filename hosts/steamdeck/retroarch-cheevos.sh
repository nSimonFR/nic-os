# shellcheck shell=bash disable=SC2154
# RetroArch quits a game it cannot log into RetroAchievements for ("Login required"),
# so offline launches die after ~17 s. Achievements stay on only for CHEEVOS_ACCOUNTS
# (set by retroarch-cheevos in per-user-saves.nix) and only while the site answers.
main="$HOME/.var/app/net.retrodeck.retrodeck/config/retroarch/retroarch.cfg"
active="${XDG_STATE_HOME:-$HOME/.local/state}/nic-per-user-saves/active"

# RetroArch rewrites retroarch.cfg on exit, which would undo the change.
if pgrep -x retroarch >/dev/null; then
  echo "RetroArch running: skipped"
  exit 0
fi

account=$(basename "$(readlink -f "$active")")
cheevos=false
case " ${CHEEVOS_ACCOUNTS[*]} " in
*" $account "*)
  if curl -sS -m 5 --retry 2 --retry-delay 2 --retry-all-errors -o /dev/null https://retroachievements.org/; then
    cheevos=true
  fi
  ;;
esac

if grep -q "^cheevos_enable = \"$cheevos\"" "$main" 2>/dev/null; then exit 0; fi
if grep -q '^cheevos_enable = ' "$main" 2>/dev/null; then
  sed -i "s|^cheevos_enable = .*|cheevos_enable = \"$cheevos\"|" "$main"
else
  printf 'cheevos_enable = "%s"\n' "$cheevos" >>"$main"
fi
echo "cheevos_enable = $cheevos ($account)"
