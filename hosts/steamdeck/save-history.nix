# Game save history: a local restic snapshot of ~/retrodeck/saves (links followed) every
# minute (skipped when nothing changed), so a save overwritten by an older copy is a
# restore away; every hour, `restic copy` sends the snapshots Storj does not have yet.
# README: "Save history".
{ config, pkgs, ... }:
let
  home = config.home.homeDirectory;
  restic = "${pkgs.restic}/bin/restic";
  localRepo = "${home}/.local/share/save-history";
  saves = "${home}/retrodeck/saves";
  # Also in each snapshot, as /states and /emudeck (the latter while EmuDeck is kept as a
  # way back; its per-account saves are not used any more).
  states = "${home}/retrodeck/states";
  emudeck = "${home}/Emulation/saves";
  # restic stores a symlink as a link, and per-user-saves links each split Wii game's
  # folder to the active account's: snapshot a copy with the links followed instead. rsync keeps mtimes, so unchanged files stay unchanged for restic.
  # Created by systemd (StateDirectory) before it enters it as WorkingDirectory.
  stage = "${config.xdg.stateHome}/save-history-stage";
  # Fixed password for both repositories: the local one never leaves the Deck, and Storj
  # already encrypts end to end with the access grant's passphrase.
  password = "${pkgs.coreutils}/bin/echo saves"; # absolute: the units set a minimal PATH
  local = {
    repository = localRepo;
    passwordCommand = password;
    runCheck = false;
  };
  # The Storj copy forgets with the same policy, so it never drops a snapshot the local
  # repository still has (restic copy would send it again the next hour).
  retention = [
    "--keep-within 2d"
    "--keep-hourly 72"
    "--keep-daily 30"
    "--keep-weekly 26"
  ];
in
{
  services.restic = {
    enable = true;
    backups.saves = local // {
      initialize = true;
      # Relative to WorkingDirectory: an absolute path also records its parents
      # (/home/deck changes all the time), so --skip-if-unchanged would never skip.
      paths = [ "." ];
      # rsync -L fails on links that point nowhere: excluded by name.
      backupPrepareCommand = ''
        set -eu
        # A prune cut short (Deck switched off) leaves a lock that fails every snapshot.
        ${restic} unlock || true
        dangling=$(${pkgs.coreutils}/bin/mktemp)
        trap '${pkgs.coreutils}/bin/rm -f "$dangling"' EXIT
        ${pkgs.findutils}/bin/find ${saves} -xtype l -printf '/%P\n' > "$dangling"
        ${pkgs.rsync}/bin/rsync -aL --delete --delete-excluded \
          --exclude=/by-user/.backup --exclude=/by-user/.pre-split \
          --filter='protect /states' --filter='protect /emudeck' \
          --exclude-from="$dangling" ${saves}/ ${stage}/
        copy() {
          [ -d "$1" ] || return 0
          ${pkgs.findutils}/bin/find "$1" -xtype l -printf '/%P\n' > "$dangling"
          ${pkgs.rsync}/bin/rsync -aL --delete --delete-excluded --exclude=/by-user \
            --exclude-from="$dangling" "$1/" "$2/"
        }
        copy ${states} ${stage}/states
        copy ${emudeck} ${stage}/emudeck
      '';
      extraBackupArgs = [ "--skip-if-unchanged" ];
      timerConfig.OnCalendar = "minutely";
    };
    # Pruning takes an exclusive lock and repacks: once a day, not with every snapshot.
    backups.saves-prune = local // {
      paths = [ ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
      };
      pruneOpts = retention;
    };
  };
  systemd.user.services.restic-backups-saves.Service = {
    StateDirectory = "save-history-stage";
    WorkingDirectory = stage;
  };

  systemd.user.services.restic-saves-storj = {
    Unit.Description = "Copy the game save history to Storj";
    Service = {
      Type = "oneshot";
      Environment = [
        "RESTIC_REPOSITORY=rclone:backend:deck-saves/restic"
        # rclone remote `backend`: a Storj grant for the deck-saves bucket only, copied
        # by hand from Decky Cloud Save's config (not in Nix: it is a secret).
        "RCLONE_CONFIG=${home}/.config/rclone/rclone.conf"
        "PATH=${pkgs.rclone}/bin"
        # Quoted: the value has a space, which systemd rejects in a bare assignment.
        "\"RESTIC_PASSWORD_COMMAND=${password}\""
        "RESTIC_FROM_REPOSITORY=${localRepo}"
        "\"RESTIC_FROM_PASSWORD_COMMAND=${password}\""
        "RESTIC_CACHE_DIR=%C/restic-saves-storj"
      ];
      # First run only: same chunker as the local repository, so copies deduplicate.
      # "-": fails harmlessly once the repository exists.
      ExecStartPre = [
        "-${restic} init --copy-chunker-params"
        # A run cut short (Deck switched off) leaves a lock that fails every later copy: it
        # stopped the uploads for 31 h. unlock only removes locks whose process is gone.
        "-${restic} unlock"
      ];
      ExecStart = [
        "${restic} copy"
        # --max-unused unlimited: prune deletes only wholly unused packs and downloads
        # nothing (Storj bills and caps downloads).
        "${restic} forget --prune --max-unused unlimited ${toString retention}"
      ];
      # Offline, asleep, or Wi-Fi not up yet: retry instead of waiting an hour.
      Restart = "on-failure";
      RestartSec = "10min";
      Nice = 10;
      IOSchedulingClass = "idle";
    };
  };
  systemd.user.timers.restic-saves-storj = {
    Unit.Description = "Copy the game save history to Storj every hour";
    Timer = {
      OnCalendar = "hourly";
      Persistent = true; # catch up after the Deck was asleep or off
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
