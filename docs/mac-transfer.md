# Moving to a new Mac

The order that avoids the traps of the last move (planned 5 h, took 11). Copy
scripts and the list of personal folders live outside this public repo.

## D-1, old Mac

- Push every repo and branch.
- `mac-app-inventory > old.txt`: decide copy or drop for each line. Sandboxed apps
  keep data in `~/Library/{Containers,Group Containers}`, which an agent shell
  can't read: run it as `ssh <user>@localhost mac-app-inventory`.
- Export what has an export: Raycast (`.rayconfig`), `defaults export` of
  `com.apple.dock`, `com.apple.spaces`, `com.stonerl.Thaw`.
- An MDM may impose the account name: set `macUsername` in `flake.nix` first.

## D-day

1. Bootstrap (README, "MacOS - Install"), `caffeinate` on both Macs.
2. Sign in to the App Store, run `brew-install-skipped`.
3. Log in before anything resumes work: Claude Code and Codex (before T3 restarts
   threads), `gh` for each account, the password manager. The Keychain doesn't move.
4. Tailnets: fresh logins, then re-pin the old node IP in the admin console. Never
   stop tailmux from an agent session: its API route goes through it.
5. Copy, then freeze the old Mac for real: disable its login items or cut its
   network (a relaunched T3 resumed threads, a browser profile went stale).
   Rename it `…-old`. Strip Electron `Singleton*` locks from copied app data.
   Mirror deletions (`rsync --delete`) for version-controlled folders.
6. Permissions, by hand: Full Disk Access for
   `~/.local/libexec/mautrix-imessage/mautrix-imessage`; Accessibility for Thaw,
   Raycast, Rocket, Maccy, T3; Screen Recording for Thaw, T3; Thaw's file dialog
   for `com.apple.MenuBar.plist`. T3 and the bridge are re-signed with a local
   certificate (`desktop.nix`, log `~/Library/Logs/mac-codesign.log`), so their grants
   survive rebuilds; grant them after its first run. Other nix apps are ad-hoc
   signed: their grants break at each rebuild.
7. Add desktops in Mission Control (macOS keeps fewer; yabai can't create them),
   then `mac-desktop-setup`.
8. `mac-doctor` until every line is ✓.

## Before wiping the old Mac

- `mac-app-inventory` on both Macs, diffed: every line copied or dropped on purpose.
- Files changed on the old Mac since the copy (`find ~ -newer <marker>`).
- ssh, GPG and age keys present on the new Mac; D-1 exports saved elsewhere.
