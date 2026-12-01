# steamdeck

Stock SteamOS: Valve ships the OS and its updates. nic-os puts it on the tailnet,
lets rpi5 and nBookPro in over key-only SSH, and manages the `deck` user's Home Manager.

Set up, once, on the Deck (Desktop Mode → Konsole):

```sh
curl -fsSL https://raw.githubusercontent.com/nSimonFR/nic-os/main/hosts/steamdeck/bootstrap.sh | bash
```

It asks for a `deck` password if none is set (sudo needs it), shows a Tailscale login
QR code, blocks sleep while plugged in, installs Nix and applies `home.nix`.
Then, in the Tailscale console, disable key expiry on `steamdeck`.

Re-run the same command if a SteamOS update drops Tailscale, sshd or Nix.

Later `home.nix` changes, from rpi5 or the Mac:

```sh
ssh steamdeck home-manager switch --flake github:nSimonFR/nic-os#deck@steamdeck
```

## Secrets

`beszel-agent.nix` decrypts `shared/beszel-agent-steamdeck.env.age` with the deck
user's `~/.ssh/id_ed25519` (no passphrase: units read it unattended), the
`steamdeck-deck` recipient in `shared/secrets.nix`. bootstrap.sh creates that key if
missing. On a new or reinstalled Deck, or after replacing that key:

1. put its `~/.ssh/id_ed25519.pub` in `steamdeck-deck`;
2. re-encrypt (`agenix -r`) on a machine holding an existing recipient (the Mac);
3. merge to main, then apply on the Deck: the hourly `nic-os-update` does it when on
   AC, or `ssh steamdeck home-manager switch --flake github:nSimonFR/nic-os#deck@steamdeck`.

Until then the agent fails to start.

## Find My tag (OpenHaystack)

`findmy-advertise.py` makes the Deck broadcast a Find My offline-finding key, so Apple
devices nearby relay its location (works while the Deck is awake: sleep stops the radio
advertising; AC keeps it awake). `bootstrap.sh` installs `nic-findmy-advertise.service`;
it runs at boot when `~/.config/findmy/adv-key` exists (28-byte advertisement key, base64);
after adding the key, `sudo systemctl start nic-findmy-advertise`.
Keep the key out of this public repo; the matching private key stays with whoever
fetches reports (FindMy.py with an Apple account). One fixed key means a fixed BLE
address: anyone scanning can recognise the Deck, and nearby iPhones may warn about an
unknown accessory travelling with them.

Check: `systemctl status nic-findmy-advertise`; from another BLE host, scan for an
Apple `12 19` manufacturer payload at the address the unit logs.
