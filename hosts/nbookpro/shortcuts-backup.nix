# Hourly export of the Shortcuts library (iCloud-synced from the iPhone) to the
# private repo nSimonFR/shortcuts: one XML plist per shortcut, name and actions only
# (no icon, input types or widget/share-sheet settings); `shortcuts sign -i <file>
# -o x.shortcut` imports it again. iPhone personal automations
# never reach the Mac, so they stay one-step wrappers around a named shortcut.
#
# Needs, by hand and once: Full Disk Access for ~/.local/libexec/shortcuts-backup/
# shortcuts-copy (⌘⇧G in the file picker). Only that copy reads the database;
# desktop.nix signs it so the grant survives rebuilds. Check with `mac-doctor`.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  home = config.home.homeDirectory;
  state = "${home}/.local/state/shortcuts-backup";
  logs = "${home}/Library/Logs/shortcuts-backup.log";
  bin = "${home}/.local/libexec/shortcuts-backup/shortcuts-copy";

  copy = pkgs.runCommandCC "shortcuts-copy" { } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -o $out/bin/shortcuts-copy ${./scripts/shortcuts-copy.c}
  '';
  export = pkgs.writers.writePython3Bin "shortcuts-export" { flakeIgnore = [ "E501" ]; } (
    builtins.readFile ./scripts/shortcuts-export.py
  );
  backup = pkgs.writeShellApplication {
    name = "shortcuts-backup";
    runtimeInputs = [
      export
      pkgs.git
      pkgs.gh
      pkgs.coreutils
      pkgs.gnused
    ];
    text = builtins.readFile ./scripts/shortcuts-backup.sh;
  };
in
{
  # The copy is refreshed only when the build changed (compared by store path: the
  # signed copy never matches the build).
  home.activation.shortcutsBackup = lib.hm.dag.entryBefore [ "setupLaunchAgents" ] ''
    run mkdir -p "${state}" "$(dirname "${bin}")"
    if [ ! -e "${bin}" ] || [ "$(cat "${bin}.src" 2>/dev/null)" != ${copy} ]; then
      run install -m 755 ${copy}/bin/shortcuts-copy "${bin}.new"
      run mv "${bin}.new" "${bin}"
      run sh -c 'echo ${copy} > "$1"' _ "${bin}.src"
    fi
  '';

  launchd.agents.shortcuts-backup = {
    enable = true;
    config = {
      ProgramArguments = [
        bin
        (lib.getExe backup)
        "https://github.com/nSimonFR/shortcuts.git"
      ];
      RunAtLoad = true;
      StartCalendarInterval = [ { Minute = 17; } ];
      ProcessType = "Background";
      StandardOutPath = logs;
      StandardErrorPath = logs;
    };
  };
}
