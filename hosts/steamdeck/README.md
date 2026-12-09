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

`shared/findmy-advertise.py` makes the Deck broadcast a Find My offline-finding key, so Apple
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

## Per-account saves

Single-player emulated games (list in `per-user-saves.nix`) keep one save per Steam
account; party games (Mario Kart Wii, Mario Party 6, Melee, Wii Sports, NSMB Wii) stay
shared. Saves live in `~/Emulation/saves/by-user/<AccountName>/`, which Decky Cloud
Save syncs. `~/.local/state/nic-per-user-saves/active` links to the logged-in
account's folder, and the emulators reach the saves through it:

- RetroArch: per-game override `config/<core>/<rom>.cfg` sets the save and state dirs;
- Dolphin GameCube: per-game `GameSettings/<ID>.ini` sets `GCIFolderAPathOverride`;
- Dolphin Wii: `Wii/title/00010000/<hex ID>/data` is a link.

`nic-per-user-saves` flips the link to the account with the newest login in
`~/.local/share/Steam/config/loginusers.vdf`, whenever Steam rewrites that file or
`~/.steam/registry.vdf` (each login), at session start and on every Home Manager
switch. It waits until both files have been quiet for 4 s: Steam writes the one naming
the new account last, while the unit still runs, and that trigger is lost (a login once
kept the previous account's saves). Not `registry.vdf`'s `AutoLoginUser` alone: an offline login (no Wi-Fi) leaves
it on the previous account until Steam reaches its servers. It skips wiring an
emulator that is running. To split another game, add it to the lists: saves made
before the split are copied to every account once (originals stay; Wii ones move to
`by-user/.pre-split/`). If neither file names an account, the first one listed wins.

RetroArch has one RetroAchievements login (Nico's): the same unit turns achievements
on only for the accounts in `cheevosAccounts`, so other players never unlock on it.

## One RetroArch at a time

The EmuDeck launcher shows nothing for about 11 s (it runs `git pull` and copies its
launchers) before RetroArch opens, so a second press on Play starts a second RetroArch
on the same game. Both write the in-game save when they close, and the last one to close
wins: an idle duplicate once wrote the old save over an hour of play.
`nic-retroarch-single-instance` (`retroarch-single-instance.nix`, user unit in Game Mode)
checks every second and SIGKILLs any RetroArch started within 30 s of the oldest one. It
has saved nothing by then, and SIGKILL skips its save on exit; the first copy stays on
screen. Copies started further apart (an old one stuck on exit) are left alone. Its kills are in `journalctl --user -u nic-retroarch-single-instance`.

## Save history

`nic-save-history` (`save-history.nix`, user unit) copies every file under
`~/Emulation/saves` (in-game saves and save states, any emulator, at most 16 MB) each
time it is written, into `~/.local/share/nic-save-history/<same path>/<YYYYmmdd-HHMMSS>`,
and keeps the last 50 distinct versions per file. Not under `~/Emulation/saves`, so Decky
Cloud Save does not upload it; `by-user/.backup` and `.pre-split` are skipped. To bring a
save back: quit the game, copy the version over the file (back up the current one first).

## ROM hacks and RetroAchievements

RetroAchievements identifies a game by the MD5 of the ROM RetroArch loads, and RetroArch
hashes it after applying a soft-patch (`.ips` beside the ROM): a hack, patched in place
or soft-patched, is an unknown game. Run the vanilla dump and put the changes in a cheat
instead: cheats apply after the hash, achievements count in softcore. Pokémon Emerald
runs vanilla with `cheats/mGBA/Pokemon - Emerald.cht` (instant text + Union Room fix;
source in the private PERSO repo, `notes/emerald-cheats`), applied at launch by
`apply_cheats_after_load` in its RetroArch per-game override.
