# restic's REST server for the Steam Deck's game-save history (hosts/steamdeck/save-history.nix).
# Append-only, so the Deck can add snapshots but never delete them; pruned here instead.
# The repository is on /mnt/data, so storj-backup.nix takes it off-site every night.
{ config, ... }:
let
  port = 8111;
  dataDir = "/mnt/data/restic-deck";
in
{
  services.restic.server = {
    enable = true; # socket-activated (the module's own restic-rest-server.socket)
    listenAddress = "127.0.0.1:${toString port}";
    inherit dataDir;
    appendOnly = true;
    # Tailnet only (Tailscale Serve below); restic encrypts the repository itself.
    extraFlags = [ "--no-auth" ];
  };

  # Same retention as the Deck's local repository, minus the 2-day "every snapshot".
  services.restic.backups.deck-saves-prune = {
    user = "restic";
    repository = "${dataDir}/deck";
    passwordFile = config.age.secrets.restic-deck-saves.path;
    pruneOpts = [
      "--keep-hourly 72"
      "--keep-daily 30"
      "--keep-weekly 26"
    ];
    timerConfig = {
      OnCalendar = "*-*-* 04:00:00"; # before storj-daily at 04:30
      Persistent = true;
    };
  };

  systemd.services = {
    restic-rest-server.unitConfig.RequiresMountsFor = [ dataDir ];
    restic-backups-deck-saves-prune.unitConfig.RequiresMountsFor = [ dataDir ];
  };

  nic.services.deck-saves = {
    backup = [ "mnt-data" ];
    appUnits = [ "restic-rest-server.service" ];
    public = {
      port = 8110;
      backend = "http://127.0.0.1:${toString port}";
      funnel = false;
      authenticated = false;
    };
  };
}
