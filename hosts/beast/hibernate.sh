#!/usr/bin/env bash
# Hibernates from the desktop session. An open Bitwarden keeps its keys in
# memfd_secret, and the kernel then refuses to hibernate at all
# (bitwarden/clients#21661), so close it first and reopen it, locked, on wake.
# Its own way out (SECURE_KEY_CONTAINER_BACKEND=mlock) could write the vault key
# to the unencrypted swapfile.
#   beast-hibernate         hypridle and the power menu
#   beast-hibernate button  power key: logind handles it unless Bitwarden blocks it
#   beast-hibernate wake    hypridle, after any sleep
closed=$XDG_RUNTIME_DIR/beast-hibernate.bitwarden
app='bitwarden-desktop-.*/app\.asar'

reopen() {
  if [ -e "$closed" ]; then
    rm -f "$closed"
    setsid -f bitwarden >/dev/null 2>&1 9>&-
  fi
}
blocked() { grep -q disabled /sys/power/disk; }

case ${1:-} in
wake)
  reopen
  exit 0
  ;;
button) blocked || exit 0 ;;
esac

# The power key can arrive twice (two input devices).
exec 9>"$XDG_RUNTIME_DIR/beast-hibernate.lock"
flock -n 9 || exit 0

# With a sleep lock held (T3 running) systemctl refuses: leave Bitwarden alone.
if ! systemd-inhibit --list --no-legend --mode=block | grep -qE '(^|[: ])sleep' &&
  pkill -u "$UID" -f "$app"; then
  touch "$closed"
  for _ in {1..40}; do
    blocked || break
    sleep 0.5
  done
fi
if ! systemctl hibernate; then
  reopen
  exit 1
fi
