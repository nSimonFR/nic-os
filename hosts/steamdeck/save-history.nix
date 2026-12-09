# Game save history with restic: a local snapshot of ~/Emulation/saves every minute
# (skipped when nothing changed), and an hourly one to rpi5's append-only rest-server
# (hosts/rpi5/platform/deck-saves.nix), which Storj gets from there. README: "Save history".
{ config, pkgs, ... }:
let
  home = config.home.homeDirectory;
  savesDir = "${home}/Emulation/saves";
  common = {
    initialize = true;
    # Relative to WorkingDirectory: an absolute path also records its parents
    # (/home/deck changes all the time), so --skip-if-unchanged would never skip.
    paths = [ "." ];
    exclude = [
      "by-user/.backup"
      "by-user/.pre-split"
    ];
    extraBackupArgs = [ "--skip-if-unchanged" ];
    runCheck = false;
  };
in
{
  services.restic = {
    enable = true;
    backups.saves = common // {
      repository = "${home}/.local/share/save-history";
      # Local repository of game saves on the Deck itself: the password protects nothing.
      passwordCommand = "echo saves";
      timerConfig.OnCalendar = "minutely";
      pruneOpts = [
        "--keep-within 2d"
        "--keep-hourly 72"
        "--keep-daily 30"
        "--keep-weekly 26"
      ];
    };
    # Append-only on the server: no forget/prune here (rpi5 prunes).
    backups.saves-rpi5 = common // {
      repository = "rest:https://rpi5.gate-mintaka.ts.net:8110/deck";
      passwordCommand = "${pkgs.age}/bin/age -d -i ${home}/.ssh/id_ed25519 ${../../shared/restic-deck-saves.age}";
      timerConfig = {
        OnCalendar = "hourly";
        Persistent = true; # catch up after the Deck was asleep or offline
      };
    };
  };
  systemd.user.services.restic-backups-saves.Service.WorkingDirectory = savesDir;
  systemd.user.services.restic-backups-saves-rpi5.Service.WorkingDirectory = savesDir;
}
