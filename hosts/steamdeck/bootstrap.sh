#!/usr/bin/env bash
# Steam Deck (stock SteamOS) → tailnet + key-only SSH, so rpi5 and nBookPro can drive it.
# Run as `deck` in Desktop Mode → Konsole; safe to re-run (after a SteamOS update, say):
#   curl -fsSL https://raw.githubusercontent.com/nSimonFR/nic-os/main/hosts/steamdeck/bootstrap.sh | bash
set -euo pipefail

# nic-os ref for the Home Manager config (a branch, to try one before merging).
NIC_OS_REF=${NIC_OS_REF:-main}
# tailscale-dev/deck-tailscale, pinned: it runs as root.
DECK_TAILSCALE_REV=4691bb20d492ae9b2f5121c3eaf6e2dc1950e73f

[ "$(id -un)" = deck ] || {
  echo "run as the deck user" >&2
  exit 1
}

# 1. sudo needs a password; a new Deck has none.
if [ "$(passwd -S deck | awk '{print $2}')" != P ]; then
  echo "Choose a password for 'deck' (used by sudo):"
  passwd </dev/tty
fi

# 2. Key-only SSH. The deck user's own key decrypts its agenix secrets (README).
[ -f ~/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -C deck@steamdeck -f ~/.ssh/id_ed25519
ssh-keygen -y -P "" -f ~/.ssh/id_ed25519 >/dev/null 2>&1 || {
  echo "$HOME/.ssh/id_ed25519 has a passphrase: services can't decrypt with it (README, Secrets)" >&2
  exit 1
}
# User units (beszel-agent, nic-os-update) run without a session.
loginctl enable-linger deck
install -d -m 700 ~/.ssh
touch ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
[ -z "$(tail -c1 ~/.ssh/authorized_keys)" ] || echo >>~/.ssh/authorized_keys
# The list every nic-os host trusts (shared/ssh-authorized-keys).
keys=$(curl -fsSL "https://raw.githubusercontent.com/nSimonFR/nic-os/$NIC_OS_REF/shared/ssh-authorized-keys")
while read -r t k _; do
  [ -n "$k" ] || continue
  grep -qF "$t $k" ~/.ssh/authorized_keys || echo "$t $k" >>~/.ssh/authorized_keys
done <<<"$keys"

sudo install -d /etc/ssh/sshd_config.d /etc/atomic-update.conf.d
sudo tee /etc/ssh/sshd_config.d/10-nic-os.conf >/dev/null <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
# Non-interactive SSH reads no rc file on SteamOS: put Nix on its PATH here.
SetEnv PATH=/home/deck/.nix-profile/bin:/nix/var/nix/profiles/default/bin:/usr/local/sbin:/usr/local/bin:/usr/bin
EOF
grep -q '^Include /etc/ssh/sshd_config.d/' /etc/ssh/sshd_config ||
  sudo sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
# Keep these /etc files across SteamOS updates.
printf '%s\n' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/10-nic-os.conf \
  /etc/systemd/system/nic-ac-keepawake.service /etc/udev/rules.d/90-nic-ac-keepawake.rules \
  /etc/systemd/system/nic-ssh-keepawake.service /etc/systemd/system/nic-ssh-keepawake.timer \
  /etc/systemd/system/timers.target.wants/nic-ssh-keepawake.timer \
  /etc/systemd/system/nic-findmy-advertise.service \
  /etc/systemd/system/multi-user.target.wants/nic-findmy-advertise.service \
  /etc/polkit-1/rules.d/49-nic-wifivault.rules \
  /etc/systemd/system/steam-web-debug-portforward.socket |
  sudo tee /etc/atomic-update.conf.d/nic-os.conf >/dev/null
# A new Deck has no host keys until sshd first starts; `sshd -t` needs them.
sudo ssh-keygen -A
sudo sshd -t
sudo systemctl enable --now sshd
sudo systemctl reload sshd

# 3. Tailscale (binaries in /opt/tailscale, unit on boot, works in Game Mode).
src=$(mktemp -d)
git clone -q https://github.com/tailscale-dev/deck-tailscale.git "$src"
git -C "$src" checkout -q "$DECK_TAILSCALE_REV"
(cd "$src" && sudo bash tailscale.sh)
rm -rf "$src"

# tailscaled was just restarted: wait for it before reading its state.
for _ in $(seq 20); do
  sudo /opt/tailscale/tailscale set --operator=deck 2>/dev/null && break
  sleep 1
done
if ! /opt/tailscale/tailscale status >/dev/null 2>&1; then
  echo "Log in with the QR code or the URL below:"
  sudo /opt/tailscale/tailscale up --qr --operator=deck --hostname=steamdeck
fi
/opt/tailscale/tailscale set --auto-update

# 4. No sleep while on AC, so SSH stays reachable (the power button included).
sudo tee /etc/systemd/system/nic-ac-keepawake.service >/dev/null <<'EOF'
[Unit]
Description=Block sleep while on AC power (keeps SSH reachable)
ConditionPathExists=/sys/class/power_supply/ACAD/online

[Service]
ExecCondition=/usr/bin/grep -qx 1 /sys/class/power_supply/ACAD/online
ExecStart=/usr/bin/systemd-inhibit --what=sleep --who=nic-os --why="On AC: keep SSH reachable" --mode=block /usr/bin/sleep infinity

[Install]
WantedBy=multi-user.target
EOF
sudo tee /etc/udev/rules.d/90-nic-ac-keepawake.rules >/dev/null <<'EOF'
SUBSYSTEM=="power_supply", KERNEL=="ACAD", ATTR{online}=="1", RUN+="/usr/bin/systemctl --no-block start nic-ac-keepawake.service"
SUBSYSTEM=="power_supply", KERNEL=="ACAD", ATTR{online}=="0", RUN+="/usr/bin/systemctl --no-block stop nic-ac-keepawake.service"
EOF
# 4a. No sleep while an SSH session is open, on battery too. A timer starts the inhibitor
#     when a connection reaches sshd; it ends 15 s after the last one closes.
sudo tee /etc/systemd/system/nic-ssh-keepawake.service >/dev/null <<'EOF'
[Unit]
Description=Block sleep while an SSH session is open

[Service]
ExecCondition=/usr/bin/bash -c 'ss -Htn state established "( sport = :22 )" | grep -q .'
ExecStart=/usr/bin/systemd-inhibit --what=sleep --who=nic-os --why="SSH session open" --mode=block /usr/bin/bash -c 'while ss -Htn state established "( sport = :22 )" | grep -q .; do sleep 15; done'
EOF
sudo tee /etc/systemd/system/nic-ssh-keepawake.timer >/dev/null <<'EOF'
[Unit]
Description=Look for open SSH sessions

[Timer]
OnBootSec=30s
OnUnitInactiveSec=15s

[Install]
WantedBy=timers.target
EOF
# 4b. Find My tag: broadcasts the key in ~/.config/findmy/adv-key (home.nix ships the
#     script; no key, no start). Runs as deck: raw HCI commands only need CAP_NET_RAW,
#     and the script is deck-writable, so it must not run as root.
sudo tee /etc/systemd/system/nic-findmy-advertise.service >/dev/null <<'EOF'
[Unit]
Description=Advertise the Deck as an OpenHaystack / Find My tag
After=bluetooth.service nix.mount
RequiresMountsFor=/home /nix
ConditionPathExists=/home/deck/.config/findmy/adv-key
ConditionPathExists=/home/deck/.local/share/nic-os/findmy-advertise.py

[Service]
User=deck
AmbientCapabilities=CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_RAW
NoNewPrivileges=yes
ExecStart=/usr/bin/python3 -I /home/deck/.local/share/nic-os/findmy-advertise.py --key-file /home/deck/.config/findmy/adv-key
Restart=on-failure
RestartSec=30

[Install]
WantedBy=multi-user.target
EOF
# 4c. wifivault (wifivault.nix) runs as a deck user unit; outside the on-screen session
#     NetworkManager asks for admin auth to add profiles or read their passwords.
sudo install -d /etc/polkit-1/rules.d
sudo tee /etc/polkit-1/rules.d/49-nic-wifivault.rules >/dev/null <<'EOF'
polkit.addRule(function (action, subject) {
  if (subject.user == "deck" &&
      (action.id == "org.freedesktop.NetworkManager.settings.modify.system" ||
       action.id == "org.freedesktop.NetworkManager.settings.modify.own")) {
    return polkit.Result.YES;
  }
});
EOF

# 4d. SteamOS forwards Steam's debugger (localhost:8080, full control of the client, no password)
#     to the network on port 8081. Decky only needs localhost.
sudo systemctl mask --now steam-web-debug-portforward.socket

sudo systemctl daemon-reload
sudo udevadm control --reload
sudo systemctl enable --now nic-ac-keepawake.service
sudo systemctl enable --now nic-ssh-keepawake.timer
sudo systemctl enable nic-findmy-advertise.service
sudo systemctl try-restart nic-findmy-advertise.service

# 5. Nix (Determinate's installer keeps /nix in /home, so it survives SteamOS updates),
#    then Home Manager from nic-os.
# Upstream Nix: Determinate Nix writes /usr/local/bin, read-only on SteamOS.
if [ ! -e /nix/var/nix/profiles/default/bin/nix ]; then
  [ ! -e /nix/receipt.json ] || sudo /nix/nix-installer uninstall --no-confirm
  # The uninstall deletes SteamOS's /nix offload dir under its live bind mount.
  if findmnt -no SOURCE /nix | grep -q deleted; then
    sudo umount /nix
    sudo mkdir -p /home/.steamos/offload/nix
    sudo systemctl start nix.mount
  fi
  curl -sSfL https://install.determinate.systems/nix |
    sh -s -- install steam-deck --prefer-upstream-nix --no-confirm
fi
# shellcheck disable=SC1091
. /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
nix run github:nix-community/home-manager/release-26.11 -- switch -b hm-backup \
  --flake "github:nSimonFR/nic-os/$NIC_OS_REF#deck@steamdeck"
echo
echo "Done: $(/opt/tailscale/tailscale ip -4) — reach it as 'ssh steamdeck'."
