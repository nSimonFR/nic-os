# Makes ShowMyCards a read-only mirror of Moxfield: decks → lists, the public collection →
# inventory, trade binders → storage locations.
#
# No push direction: Moxfield's token endpoint needs a Turnstile CAPTCHA
# (moxfield/moxfield-public#143).
#
# The pull is tolerated, not allowed: their ToS §4(c)(5) forbids robots without written
# approval (support@moxfield.com). So: serial fetches, a 3 s delay, backoff, an honest
# User-Agent and a hash check.
#
# Decks are discovered per user; `showIllegal=true` is needed or unfinished decks are hidden.
# Reconciliation is a diff: ShowMyCards' import only adds, so recreating would duplicate.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  stateDir = "/var/lib/moxfield-sync";

  # Moxfield usernames whose DECKS to sync. The search matches AUTHORS, not just the
  # creator, so co-authored decks already arrive through either account — "Pixie
  # Dust" is owned by Hexaphrodite and reachable via nSimon alone. Listing
  # Hexaphrodite as well widens this to *all* of their decks, co-authored or not.
  # Results are deduped by publicId, so the overlap costs nothing but the search.
  users = [
    "nSimon"
    "Hexaphrodite"
  ];

  # Whose COLLECTION mirrors into ShowMyCards. Deliberately one user, not `users`:
  # the inventory represents the cards physically in this house, and merging a second
  # account's collection into it would claim ownership of cards that are not here.
  collectionUser = "nSimon";

  # No binder → location map here: sync_storage_locations() creates and renames locations from
  # the collection. The publicId → location id link is in ${stateDir}/binders.json, since
  # ShowMyCards can't store a foreign id. Box or Binder is guessed from the name (cosmetic).
in
{
  # No wantedBy: only the timer (or a manual `systemctl start`) should run this.
  # A run on every activation would hammer Moxfield on each rebuild.
  systemd.services.moxfield-sync = {
    description = "Mirror Moxfield collection + decks into ShowMyCards";
    after = [
      "showmycards-proxy.socket"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    environment = {
      MOXFIELD_USERS = lib.concatStringsSep "," users;
      MOXFIELD_COLLECTION_USER = collectionUser;
      # Honest, identifiable UA with a contact route, rather than impersonating a
      # browser: if Moxfield want this traffic gone they should be able to see who
      # it is and tell us.
      MOXFIELD_USER_AGENT = "nic-os-moxfield-sync/1.0 (self-hosted personal ShowMyCards sync; +https://github.com/nSimonFR/nic-os)";
      # :8330 is the socket-activation proxy — the ONLY address that wakes the
      # sleeping backend. :13344 cold is connection-refused.
      SMC_API = "http://127.0.0.1:8330/api";
      SMC_DB = "/mnt/data/showmycards/database.db";
      STATE_DIR = stateDir;
      # Set to "1" before changing anything about the mirror: ShowMyCards has no soft delete.
      # A healthy dry run changes nothing on an unchanged collection.
      DRY_RUN = "0";
    };
    serviceConfig = {
      Type = "oneshot";
      # Runs as showmycards for read access to the 0750 sqlite DB (read-only, for
      # the printing lookups the API cannot express).
      User = "showmycards";
      Group = "showmycards";
      StateDirectory = "moxfield-sync";
      ExecStart = "${pkgs.nicos-scripts}/bin/moxfield-sync";
    };
  };

  systemd.timers.moxfield-sync = {
    description = "Daily Moxfield → ShowMyCards mirror";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 05:20:00"; # after the backup window, before the morning
      Persistent = true; # catch up a missed run if the Pi was off
      RandomizedDelaySec = "10m"; # don't hit Moxfield at a predictable instant
    };
  };
}
