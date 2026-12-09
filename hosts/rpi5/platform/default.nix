# What every service stands on: databases, backups, deploys, alerting, beast's power.
{
  imports = [
    ./databases.nix
    ./monitoring.nix
    ./beast-power.nix # beast-wake + the four-hourly "beast is idling powered-on" backstop
    ./forgejo.nix
    ./cachix-agent.nix
    ./backups.nix
    ./auto-reboot.nix
    ./memory.nix # THP off, memory cgroup on, zram writeback to the SSD, KSM
    ./psi-oom.nix # kernel OOM kill on a PSI memory stall, before the watchdog resets
    ./mem-reclaim.nix # proactive memory.reclaim of idle units, so psi-oom has less to do
    ./storj-backup.nix
    ./deck-saves.nix # rest-server for the Deck's game-save history
  ];
}
