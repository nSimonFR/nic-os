# Moving to a new Mac

What nic-os installs by itself, what it can't, and the order that avoids the traps
met on the last move (a day planned at 5 h took 11). Copy scripts and the list of
personal folders live outside this public repo.

## D-1, on the old Mac

- [ ] Push every repo and branch; note what is unpushed.
- [ ] **App-data inventory**: run `mac-app-inventory > old.txt` (below) and decide,
      per line, copy or drop. Sandboxed apps keep their data in
      `~/Library/Containers` and `~/Library/Group Containers`; an agent shell can't
      read them, `ssh <user>@localhost` can.
- [ ] Export what has an export: Raycast (`.rayconfig`), the Dock and Spaces
      (`defaults export com.apple.dock`, `com.apple.spaces`), Thaw's plist.
- [ ] Ask whether the new Mac's account name is imposed (MDM) and set
      `macUsername` in `flake.nix` before the first switch.

## D-day

1. **Bootstrap** (README, "MacOS - Install"), with `caffeinate` on both Macs.
2. **Sign in to the App Store, run `brew-install-skipped`** (App Store apps and pkg
   casks are skipped by activation).
3. **Logins before any app starts working**: Claude Code and Codex (before T3
   resumes threads), `gh` for each account, the password manager, the tailnets.
   The Keychain doesn't move: every app and CLI asks again.
4. **Tailnets**: log in fresh; a copied node state asks for a new login anyway. Re-pin
   the old node IP in the admin console if services call this Mac by IP. Never stop
   or restart tailmux from an agent session: its own API route goes through it.
5. **Copy**, then **freeze the old Mac**: quit apps *and* disable their login items,
   or cut its network. A relaunched app on the old Mac keeps writing (T3 resumed
   threads, a browser profile went stale). Rename the old Mac (`scutil --set
   ComputerName …-old`) so both don't answer to the same name. Strip Electron
   `Singleton*` lock files from copied app data. Mirror deletions for
   version-controlled folders (`rsync --delete`), or files deleted during the copy
   window come back.
6. **Permissions** (System Settings → Privacy & Security), by hand:
   - Full Disk Access: `~/.local/libexec/mautrix-imessage/mautrix-imessage`.
   - Accessibility: Thaw, Raycast, Rocket, Maccy, T3.
   - Screen Recording: Thaw, T3.
   - Thaw asks for `com.apple.MenuBar.plist` in a file dialog.
7. **Desktops**: macOS keeps fewer Spaces than the old Mac had (yabai can't create
   them without its scripting addition). Add them in Mission Control, then run
   `mac-desktop-setup` (bindings, default browser, login apps).
8. **`mac-doctor`** until it says "all good".

## Stable code signing (once per Mac)

nix-built apps and binaries are ad-hoc signed, so TCC pins each grant to one build
and asks again after every update. With a local certificate, `desktop.nix` re-signs
them and the grants survive:

Keychain Access → Certificate Assistant → Create a Certificate… → Name
`nic-os local code signing`, Identity Type *Self Signed Root*, Certificate Type
*Code Signing*. Then log out and in (or `launchctl kickstart gui/$(id -u)/org.nix-community.home.codesign`),
and grant the permissions above once more.

## Before wiping the old Mac

- [ ] `mac-app-inventory` on both Macs, diff: every line copied or dropped on purpose.
- [ ] Files changed on the old Mac after the copy (`find ~ -newer <marker>`).
- [ ] Keys and secrets present on the new Mac (ssh, GPG, age).
- [ ] Exports from D-1 saved off the Mac.

## mac-app-inventory

Lists `~/Library/{Application Support,Containers,Group Containers}` with sizes,
`/Applications` and the preference domains. Run it as `ssh <user>@localhost
mac-app-inventory` from an agent, so the sandboxed containers are readable.
