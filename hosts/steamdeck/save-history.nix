# Game save history: a local restic snapshot of ~/Emulation/saves every minute (skipped
# when nothing changed), so a save overwritten by an older copy is a restore away.
# README: "Save history".
{ config, pkgs, ... }:
let
  home = config.home.homeDirectory;
  local = {
    repository = "${home}/.local/share/save-history";
    # Local repository of game saves on the Deck itself: the password protects nothing.
    passwordCommand = "${pkgs.coreutils}/bin/echo saves"; # absolute: the unit sets a minimal PATH
    runCheck = false;
  };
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
      pruneOpts = [
        "--keep-within 2d"
        "--keep-hourly 72"
        "--keep-daily 30"
        "--keep-weekly 26"
      ];
    };
  };
  systemd.user.services.restic-backups-saves.Service.WorkingDirectory = "${home}/Emulation/saves";
}
