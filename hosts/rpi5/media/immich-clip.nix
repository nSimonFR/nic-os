# CLIP content filter for Immich Workflows, whose own filters can't look at the picture. The
# code is github:nSimonFR/immich-clip-tools; this is only the host's configuration.
#
#   AssetMetadataExtraction -> nic-clip#clipFilter(seedAlbum=…, albumIds=[…])
#
#   * beast (GPU) is usually off, so most uploads have no embedding yet: the sidecar queues
#     them, and the drain timer also starts Immich's smartSearch job, which never re-queues
#     missing embeddings itself.
#   * The step adds to the album itself: Immich reads workflow_step with no ORDER BY, so don't
#     chain assetAddToAlbums after it.
#
# Burst stacks: proposed daily at 21:30, announced on Telegram, and written to Immich only
# once approved on the review page.
{
  config,
  pkgs,
  beastHost,
  telegramChatId,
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

  telegramSend = (import ../../../shared/notify.nix { inherit pkgs; }).send {
    tokenFile = "$CREDENTIALS_DIRECTORY/telegram-token";
    chatId = telegramChatId;
    name = "immich-clip-telegram-send";
  };

  # JSON event on stdin. telegram-send always exits 0, so its reply is checked here: a
  # failure makes immich-clip announce the same stacks again the next day.
  notifyStacks = pkgs.writeShellApplication {
    name = "immich-clip-notify";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      text=$(jq -r '"📸 <b>\(.title | @html)</b>\n\(.body | @html)\n<a href=\"\(.url | @html)\">Review them</a>"')
      ${telegramSend} "$text" | jq -e '.ok == true' >/dev/null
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

    autoStack = {
      enable = true;
      mode = "review";
      # Photos saved twice: approved ones go to Immich's trash, never without asking.
      copies = true;
      # Immich user id. Alfie's photos need a key of their own first (ownerKeyFiles).
      owners = [ "3933e084-e9e3-45c4-ae05-0019b0e46d5a" ];
      review.url = config.nic.services.immich-clip.public.publicUrl;
      notify.command = [ "${notifyStacks}/bin/immich-clip-notify" ];
    };
  };

  # The agenix file is not readable by immich.
  systemd.services.immich-clip-stack-daily.serviceConfig.LoadCredential = [
    "telegram-token:${config.age.secrets.telegram-bot-token.path}"
  ];

  # Both files hold decisions Immich keeps no record of: photos taken out of an album by hand
  # (pending.sqlite), bursts marked wrong (stacks.sqlite). profiles/ can be rebuilt.
  systemd.tmpfiles.rules = [ "d /mnt/data/backups/immich-clip 0750 immich immich -" ];
  systemd.services.immich-clip-backup = {
    description = "immich-clip decisions backup";
    serviceConfig = {
      Type = "oneshot";
      User = "immich";
    };
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      OUT=/mnt/data/backups/immich-clip
      for db in pending stacks; do
        ${pkgs.sqlite}/bin/sqlite3 ${stateDir}/$db.sqlite ".backup '$OUT/$db-$STAMP.db'"
      done
      ${pkgs.findutils}/bin/find "$OUT" -name "*.db" -mtime +7 -delete
    '';
  };
  systemd.timers.immich-clip-backup = {
    description = "Daily immich-clip backup timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 04:15:00";
      Persistent = true;
    };
  };

  nic.services.immich-clip = {
    backup = [ "unit" ];
    backupUnits = [ "immich-clip-backup.service" ];

    # The review page only, not the sidecar on 8351. No tile: it opens from the Telegram
    # link, whose token is what authorizes it.
    public = {
      order = 375;
      port = 3910;
      backend = "http://127.0.0.1:8352";
      authenticated = false;
    };
  };
}
