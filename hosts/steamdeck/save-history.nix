# Game save history: a local restic snapshot of ~/Emulation/saves every minute (skipped
# when nothing changed), so a save overwritten by an older copy is a restore away; every
# hour, `restic copy` sends the snapshots Storj does not have yet. README: "Save history".
{ config, pkgs, ... }:
let
  home = config.home.homeDirectory;
  restic = "${pkgs.restic}/bin/restic";
  localRepo = "${home}/.local/share/save-history";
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
      exclude = [
        "by-user/.backup"
        "by-user/.pre-split"
      ];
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
  systemd.user.services.restic-backups-saves.Service.WorkingDirectory = "${home}/Emulation/saves";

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
      ExecStartPre = "-${restic} init --copy-chunker-params";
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
