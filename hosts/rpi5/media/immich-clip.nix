# CLIP content filter for Immich Workflows, whose own filters can't look at the picture. The
# code is github:nSimonFR/immich-clip-filter; this is only the host's configuration.
#
#   AssetMetadataExtraction -> nic-clip#clipFilter(seedAlbum=…, albumIds=[…])
#
#   * beast (GPU) is usually off, so most uploads have no embedding yet: the sidecar queues
#     them, and the drain timer also starts Immich's smartSearch job, which never re-queues
#     missing embeddings itself.
#   * The step adds to the album itself: Immich reads workflow_step with no ORDER BY, so don't
#     chain assetAddToAlbums after it.
{
  config,
  pkgs,
  beastHost,
  ...
}:

let
  stateDir = "/var/lib/immich-clip";

  beastMlUp = pkgs.writeShellApplication {
    name = "immich-clip-beast-ml-up";
    runtimeInputs = [ pkgs.curl ];
    text = ''
      curl -sf -o /dev/null --max-time 5 "http://${beastHost}:3003/ping" || exit 1
    '';
  };
in
{
  # Each pass wakes the socket-activated immich-server (~400MB cold start, a
  # frequent earlyoom kill). With beast off there is nothing new to embed.
  systemd.services.immich-clip-drain.serviceConfig.ExecCondition =
    "${beastMlUp}/bin/immich-clip-beast-ml-up";

  services.immich-clip-filter = {
    enable = true;

    # Not the project's default `clip-filter`: live workflow steps point at the plugin row by
    # name. Renaming would import a second plugin and orphan every step.
    pluginName = "nic-clip";

    # Same key as immich-api-key, decrypted a second time for the immich user —
    # see secrets.nix. The sidecar runs as `immich` so that pg_hba's
    # `local all all peer` lets it read smart_search over the unix socket with no
    # password and no extra role.
    keyFile = config.age.secrets.immich-clip-api-key.path;

    inherit stateDir;

    # Each requeue wakes immich-server. At the default 1h, 12 assets that never
    # embed did it 25 times in 26 h.
    requeueEvery = "6h";

    # Ceiling on what a workflow step may ask to wait for. Immich's workflow queue
    # runs 5 jobs and the extism plugin pool holds 5 — an unbounded wait typed
    # into a config box could pin all of them during an import.
    maxWait = 120;
  };

  nic.services.immich-clip = {
    backup = [ "none" ];
    backupNote = ''
      Two things live in ${stateDir}, and only one of them matters.

      profiles/ is a cache: each profile records exactly what it was built from
      (the prompt, or the seed asset ids), so immich-clip-profile reproduces it
      byte for byte, and the embeddings it averages live in the immich database,
      which Immich's own backup covers.

      pending.sqlite holds the queue (transient) AND the exclusion table (not).
      The exclusions are the record of every photo taken out of an album by hand;
      losing them means the next backfill puts them all back. Neither is a source
      of truth for anything but that, which is why this is still `none` — but that
      is the file to think about if that ever changes.
    '';
  };
}
