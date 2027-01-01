# steamdeck

Stock SteamOS: Valve ships the OS and its updates. nic-os puts it on the tailnet,
lets rpi5 and nBookPro in over key-only SSH, and manages the `deck` user's Home Manager.

Set up, once, on the Deck (Desktop Mode → Konsole):

```sh
curl -fsSL https://raw.githubusercontent.com/nSimonFR/nic-os/main/hosts/steamdeck/bootstrap.sh | bash
```

It asks for a `deck` password if none is set (sudo needs it), shows a Tailscale login
QR code, blocks sleep while plugged in or an SSH session is open, installs Nix and applies `home.nix`.
Then, in the Tailscale console, disable key expiry on `steamdeck`.

Re-run the same command if a SteamOS update drops Tailscale, sshd or Nix.

Later `home.nix` changes, from rpi5 or the Mac:

```sh
ssh steamdeck home-manager switch --flake github:nSimonFR/nic-os#deck@steamdeck
```

## Decky Loader

Installed by hand with Decky's official installer (root unit `plugin_loader`, files in
`~/homebrew`): it needs the `deck` password, so it stays out of Home Manager. Re-run it if
a SteamOS update removes the unit:

```sh
curl -L https://github.com/SteamDeckHomebrew/decky-installer/releases/latest/download/install_release.sh | sh
```

A Steam client update can break the installed Decky: its menu disappears while
`plugin_loader` keeps running. Decky usually ships a fixed release within days, so
`decky-update` (hourly, on AC, never during a game) installs each new stable release. It
asks Decky's own root backend (`localhost:1337`) to update and restart itself, so it
needs no sudo. Check whether the menu is loaded with `typeof window.DeckyPluginLoader` in
Steam's `SharedJSContext` (CEF debugger on `localhost:8080`).

### Browser and T3 Code in the Steam menu

`decky-browser-menu/` is a small Decky plugin (plain JS, no build) that adds "Browser" to the
Steam menu, under Store. It starts the Brave flatpak full screen, or returns to it when it is
already running. Game Mode only shows windows Steam launched, so it creates one hidden non-Steam
shortcut, "Web Browser", per Steam account. It does not use Steam's own outdated, unsandboxed
Chromium.

- `launch.sh` gives each Steam account its own Brave profile
  (`~/.var/app/com.brave.Browser/deck-browser/<Steam ID>`) and copies `brave/` next to it on every
  start. `brave-*.json` seed a new profile only.
- `brave/` is an unpacked extension: the homepage (`start.html`, edit the tiles there), the
  highlight on the focused link, and the menu the ☰ button (Escape) opens on a site.
- To use another homepage for one account, put its address in `home-url` in that profile folder.
  The tiles come back when it does not answer.
- By default D-pad, A, B and X come from Steam's own web browser layout: arrows, Enter, Back,
  keyboard; View (Ctrl+W) closes the page. Steam has no such template for PlayStation pads.
- **Controller mode** (plugin panel, off by default, per account, from the browser's next start) uses
  a normal full screen window, so it has tabs: L1/R1 change tab, Y opens the focused link in a new
  one, holding View closes it, and the left stick scrolls smoothly (`brave/pad.js`). Every other
  control still sends plain keys, so nothing fires twice. Sites that want a whole gamepad (cloud
  gaming) need another layout, chosen in Steam's controller settings.
- `layouts.py` writes our controller layouts into Steam's template folder each time the plugin loads
  (`main.py`), for the Deck and PS4/PS5 pads. The plugin selects a layout once per account, pad and
  mode, so one chosen by hand is kept.

**T3 Code** is a second entry, off until turned on in the plugin's Quick Access panel, per Steam
account, since it drives coding agents. It opens
[t3code-Game](https://github.com/ItsLimitlezz/t3code-Game), an unofficial controller version of T3
Code, as a web app in its own Brave profile (`<Steam ID>-t3`):

- `t3/build.sh` builds it from one pinned commit whose changes to upstream were read in full. There
  is no auto-update: when our T3 servers move to a new version, read the new diff, move the commit,
  rebuild. The build lives in `~/.local/share/t3-handheld` on the Deck, not in this repo.
- `t3/serve.py` serves it on `localhost:3790` while the app is open. Brave needs `/run/udev` to see
  the controller. The layout is ours: in Steam's "Gamepad with Mouse Trackpad" a trackpad click
  presses the right stick, which T3 answers with "Compact text needs a 1080p screen".
- Sign-in through T3 Connect does not work on this address. Pair each server instead: on it, run
  `t3 auth pairing create --label "Steam Deck"`, then on the Deck open
  `http://localhost:3790/pair?host=<server's tailnet address>#token=<code>`.
- `t3/ext/` handles links, which open in a second window: B goes back or returns to T3, the right
  stick scrolls.

**Playtime**: Steam shows 0 for RomM's games until Tender has loaded, which takes longer after an account
switch, and again each time a game starts. The plugin keeps the last totals Tender showed, per Steam
account, and puts them back within a second.

Decky's plugin folder is root-owned: zip the folder as `Browser Menu/` and install it through
Decky (developer mode → install from ZIP).

## Secrets

`beszel-agent.nix` decrypts `shared/beszel-agent-steamdeck.env.age` with the deck
user's `~/.ssh/id_ed25519` (no passphrase: units read it unattended), the
`steamdeck-deck` recipient in `shared/secrets.nix`. bootstrap.sh creates that key if
missing. On a new or reinstalled Deck, or after replacing that key:

1. put its `~/.ssh/id_ed25519.pub` in `steamdeck-deck`;
2. re-encrypt (`agenix -r`) on a machine holding an existing recipient (the Mac);
3. merge to main, then apply on the Deck: `nic-os-update` does it within minutes when
   on AC with no game running, or `ssh steamdeck home-manager switch --flake github:nSimonFR/nic-os#deck@steamdeck`.

Until then the agent fails to start.

## Find My tag (OpenHaystack)

`shared/findmy-advertise.py` makes the Deck broadcast a Find My offline-finding key, so Apple
devices nearby relay its location, awake or asleep: `hide_from_suspend` keeps the tag on air in
sleep. Tested 2026-12-30 to 2027-01-01 on an OLED Deck (Qualcomm QCOM2066 on UART): reports
dated during three deep sleeps, and about 0.55 % of battery per hour asleep, as before the
change. Not tested on an LCD Deck. `bootstrap.sh` installs `nic-findmy-advertise.service`;
it runs at boot when `~/.config/findmy/adv-key` exists (28-byte advertisement key, base64);
after adding the key, `sudo systemctl start nic-findmy-advertise`.
Keep the key out of this public repo; the matching private key stays with whoever
fetches reports (FindMy.py with an Apple account). One fixed key means a fixed BLE
address: anyone scanning can recognise the Deck, and nearby iPhones may warn about an
unknown accessory travelling with them.

Check: `systemctl status nic-findmy-advertise`; from another BLE host, scan for an
Apple `12 19` manufacturer payload at the address the unit logs.

## Emulation

RetroDECK (one Flatpak, `net.retrodeck.retrodeck`) runs every emulated game. ROMs, saves, states,
BIOS and cheats live in `~/retrodeck`; emulator settings in `~/.var/app/net.retrodeck.retrodeck`,
written by the emulators themselves, so they are not in Nix. A Steam tile runs
`/usr/bin/flatpak run net.retrodeck.retrodeck "<rom>"`.

`flatpak.nix` pins its version: the first start after an update stops on a backup question and a
changelog, which should not happen to someone starting a game. After moving the pin, start RetroDECK
once in Desktop Mode and answer them.

Settings that are ours, to set again on a fresh install:

- RetroArch: A/B and X/Y swapped in `config/remaps/<core>/<core>.rmp`; View is the hotkey (View + R2
  fast-forwards at 4x on mGBA); RetroAchievements login.
- Dolphin: `EnableCheats = True`, 16:9 and skip-intro codes in `GameSettings/<ID>.ini`, and an empty
  `LanguageCode` (RetroDECK ships no translations: any value stops the game on an error box).
- Dolphin controllers (`dolphin-pad-order.nix`): GameCube ports and Wiimotes are bound to the physical
  controllers by name, in connection order (Steam reorders its virtual pads when a game starts, so they
  can't be bound by slot). The Deck's own controls are player 1 handheld and come after
  the external controllers docked; `nic-dolphin-deck-pad` forwards them to a fixed device, "Nic Deck pad",
  since Steam moves them to another virtual pad after launch. Four external controllers leave the Deck out. Bindings
  come from `<ini>.nic-template` (Xbox layout) in Dolphin's config dir; pads with another layout (the Twin
  USB PS2 adapter) get a translation table (`LAYOUTS`; Dolphin names BTN_JOYSTICK buttons "Button N"). Remapped on every (dis)connect while Dolphin is closed.
  Mario Kart Wii (`GC_PAD_WII`) gets GameCube pads only: its Wiimotes are off in `GameSettings/RMCP01.ini`.
  Docked on a TV it sets Dolphin's internal resolution to 3x (1920 wide), 2x handheld. Emulator tiles need Steam's
  per-game resolution on Native (Default = 720p docked): CDP `SteamClient.Apps.SetAppResolutionOverride(appid, "Native")`.
  Wii Sports, Galaxy 1/2 and NSMBW only read Wiimotes: there the pads stay emulated Wiimotes.

RetroDECK's own multi-user mode is not used: it never runs when a game is started from a tile.

### Games from RomM

[Tender](https://github.com/danielcopper/romm-tender) shows RomM's games in Steam: tile and cover, download on
demand, start through RetroDECK, and, where switched on, saves carried through RomM (RetroArch systems; not
GameCube or Wii). It runs as the user service `nic-tender`, without Decky (`tender.nix`; package
`pkgs/desktop/romm-tender.nix`, built from a commit until a release after 0.33.1 exists). Its panel is in the
Quick Access menu.

To add a game, put it in RomM. Both Steam accounts always get the same games: a platform switched on in one
account is on for the other, and Tender adds new games by itself each time it starts (`nic.tender.mirrorAccounts`;
off on beast). Then press Download on the game's page; a file already here is linked without asking. A sync that
would remove a tile waits for the Sync button. Switching a platform off must be done in both accounts.

Tender knows one player per machine. Here each Steam account has its own profile (settings, RomM sign-in,
database, artwork) in `romm-tender/<AccountName>/` under `~/.config`, `~/.local/share`, `~/.cache` and
`~/.local/state`. `tender.sh` picks the profile from the same link as the saves, and `nic-per-user-saves` stops
Tender before that link moves and starts it after: a Tender still running for the other account could move or
upload the wrong player's saves. It gets 5 s to stop, else a slow RomM would hold up the switch.
`romm-tender-steam-account.patch` tells it which Steam folder is the account's;
upstream takes the last modified one, which is often the other player's.

First use, once per Steam account: in RomM (signed in as that player), Settings > API Tokens, create a token and
press Pair; in Tender's Settings > Connections, Sign in > Pairing code.
Each player needs their own RomM account before switching save sync on: with a shared one, one player's save
would replace the other's.

beast runs Tender too, for one account and without the per-account link (`hosts/beast/tender.nix`): download games
in Big Picture, start them from there or from the desktop client. Its Dolphin takes the connected controllers only,
renders at the window's size and uses the 16:9 codes (`dolphin-pad-order.nix`). GameCube, Wii and PS2 saves are backed up
from there too, but not carried between beast and the Deck: copy them by hand, both emulators closed.

Cheats live in RomM too, in the game's folder there: `cheats/<RetroArch core>/<rom>.cht` or
`cheats/dolphin/<game ID>.ini` (game page > Files). `romm-files.py` (user service `nic-romm-files`) copies them here and
turns them on each time Tender starts, so restart Steam after changing one. RomM keeps no older versions; rpi5 backs
them up each night.

The same service handles the game's `mod` folder in RomM, which Tender itself never downloads:

- `mod/dolphin/<first 3 letters of the game ID>.zip`: HD textures, any archive holding a folder of that name. Unpacked
  to `~/retrodeck/texture_packs/Dolphin/Textures/<ID>` once the game is on this machine (also right after its
  download), and again when the zip changes. A folder put there by hand is left alone. To remove a pack, delete that
  folder and the zip in RomM. Not backed up, like the ROMs.
- `mod/retroarch/<core>/<rom>.opt`: core options for one game, copied only if it has none yet, since RetroArch saves the
  player's changes there.

ROM files are shared: a game downloaded on one account is linked on the other, and
uninstalling it removes it for both.

## Per-account saves

Every RetroArch game, and the single-player GameCube and Wii games listed in `per-user-saves.nix`, keep one save per Steam
account; party games (Mario Kart Wii and Double Dash, Mario Party 6, Melee, Wii Sports, NSMB Wii,
Mario sports games, Monkey Ball 2) stay shared. Saves live in `~/retrodeck/saves/by-user/<AccountName>/`.
`~/.local/state/nic-per-user-saves/active` links to the logged-in account's folder, and the emulators reach the saves through it:

- RetroArch: `retroarch.cfg` sets the save and state dirs, sorted by ROM folder; the first games split have a
  per-game override `config/<core>/<rom>.cfg` that turns the sorting off;
- Dolphin GameCube: per-game `GameSettings/<ID>.ini` sets `GCIFolderAPathOverride`;
- Dolphin Wii: `Wii/title/00010000/<hex ID>/data` is a link.

`nic-per-user-saves` flips the link to the account with the newest login in
`~/.local/share/Steam/config/loginusers.vdf`, whenever Steam rewrites that file or
`~/.steam/registry.vdf` (each login), at session start and on every Home Manager
switch. It waits until both files have been quiet for 4 s: Steam writes the one naming
the new account last, while the unit still runs, and that trigger is lost (a login once
kept the previous account's saves). Not `registry.vdf`'s `AutoLoginUser` alone: an offline login (no Wi-Fi) leaves
it on the previous account until Steam reaches its servers. It skips wiring an
emulator that is running. To split another GameCube or Wii game, add it to the lists: saves made
before the split are copied to every account once (originals stay; Wii ones move to
`by-user/.pre-split/`). If neither file names an account, the first one listed wins.

RetroArch has one RetroAchievements login (Nico's): `nic-retroarch-cheevos` turns achievements
on only for the accounts in `cheevosAccounts`, so other players never unlock on it, and only
while retroachievements.org answers. Offline, RetroArch quits a game it cannot log in for
(`Login required`, ~17 s after launch), so the setting is switched off until the network is back.
It re-checks when `/run/NetworkManager/resolv.conf` changes, every 2 min, and after each
account switch; it skips while RetroArch runs (the cfg is rewritten on exit).

## Save backup

Saves are backed up through RomM: Tender uploads them after each game, RomM keeps the last 10 versions, and rpi5's
nightly backup takes them to Storj. A game played offline is uploaded the next time that player starts it online.

GameCube, Wii and PS2 saves, which Tender does not sync yet ([upstream #901](https://github.com/danielcopper/romm-tender/issues/901)),
go up by `save-backup.py` (user timer `nic-save-backup`, every 10 min, never during a game): one zip per game in the slot
`backup-<machine>`, last 10 versions. It is a backup only: nothing comes back by itself, and each machine keeps its own saves.
**To restore:** close the emulator, download the zip from the game's page in RomM, unzip it in `~/retrodeck/saves`. A save not
split per account is in both accounts' RomM; the PS2 zip is the two memory cards, so it holds every PS2 game. Retro Rewind's saves are in the
Mario Kart Wii zip; another mod with its own save folder has to be added to `MODS` in `save-backup.py`.

**Not backed up:** save states.

Two emulators open on the same game overwrite each other: the last one closed wins. Tender can bring back an older
version from the game's page.

## Pokémon trades

mGBA's libretro core has no link cable, so trades run on the gpSP core: it emulates
the GBA Wireless Adapter over RetroArch netplay (Union Room), each side with its own
game and save. Both cores read the same 128 KiB `.srm`; states differ, so the gpSP
override `config/gpSP/Pokemon - Emerald.cfg` turns auto states off, and
`config/gpSP/Pokemon - Emerald.opt` sets `gpsp_serial = "rfu"`.
`per-user-saves.nix` lists gpSP too, so each Steam account trades with its own save.

On the Deck, the Steam shortcut "Pokemon - Emerald (trade)" runs
RetroDECK's RetroArch on our own gpSP core (`--host`) and
waits for a player. On nBookPro, `emerald-trade` copies wycer's save from the Deck,
connects to it, and copies the save back when RetroArch quits (the Deck's copy is kept
as `.srm.bak-trade-<time>`; `emerald-trade push` retries a failed copy). RetroArch
(1.22.2) and the gpSP build must match on both sides: update both from the buildbot
together. RetroDECK's bundled gpSP is older and lacks wireless fixes, so the Deck keeps
its own in `~/.var/app/net.retrodeck.retrodeck/config/retroarch/own-cores/` (`cores` there is
a link into the app). Neither core is in Nix.

## ROM hacks and RetroAchievements

RetroAchievements identifies a game by the MD5 of the ROM RetroArch loads, and RetroArch
hashes it after applying a soft-patch (`.ips` beside the ROM): a hack, patched in place
or soft-patched, is an unknown game. Run the vanilla dump and put the changes in a cheat
instead: cheats apply after the hash, achievements count in softcore. Pokémon Emerald
runs vanilla with `~/retrodeck/cheats/retroarch/mGBA/Pokemon - Emerald.cht` (instant text + Union Room fix;
source in the private PERSO repo, `notes/emerald-cheats`), applied at launch by
`apply_cheats_after_load` in its RetroArch per-game override.
