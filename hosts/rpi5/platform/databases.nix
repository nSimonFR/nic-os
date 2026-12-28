{ lib, ... }:
let
  pgHost = "127.0.0.1";
  pgPort = 5432;
  redisHost = "127.0.0.1";
  redisPort = 6379;
  redisName = "shared";
in
{
  services.postgresql = {
    enable = true;

    # freereps' migrations need TimescaleDB (hypertables). The Apache edition: the community build
    # is unfree and not in cache.nixos.org, and FreeReps uses none of its features.
    extensions = ps: with ps; [ timescaledb-apache ];
    # TCP needed for Docker --network=host containers (peer auth over unix socket doesn't work in Docker).
    # nixpkgs sets listen_addresses at regular priority via enableTCPIP; mkForce overrides it.
    settings = {
      listen_addresses = lib.mkForce pgHost;

      # Keep this a list: definitions merge, and the immich module adds `vchord.so`. A plain string
      # or mkForce would drop it and break Immich's search.
      shared_preload_libraries = [ "timescaledb" ];

      # Default is 16 background workers, and TimescaleDB sizes this for a
      # server that is not also running Immich, AFFiNE, Sure, Dawarich and
      # Home Assistant on 4 GB. Each worker is a full Postgres backend
      # (17–23 MB RSS measured on this box). freereps has no compression or
      # retention jobs to run — only the per-database scheduler — so 2 is
      # generous. Stays under the default max_worker_processes = 8.
      "timescaledb.max_background_workers" = 2;

      # Belt and braces. nixpkgs builds with -DSEND_TELEMETRY_DEFAULT=false, so
      # the compiled-in default is already off — but it builds with
      # USE_TELEMETRY ON, so the reporting code and this GUC are both present
      # and one cmakeFlags change upstream would silently switch it back on.
      # Stating it here makes the answer independent of the build flags.
      "timescaledb.telemetry_level" = "off";

      # ── Memory tuning for 4 GiB RPi5 ──────────────────────────────────
      # Defaults (128 MB shared_buffers, 100 max_connections, 4 GB
      # effective_cache_size) are tuned for a much larger machine.
      shared_buffers = "64MB";
      effective_cache_size = "512MB";
      work_mem = "2MB";
      maintenance_work_mem = "32MB";
      max_connections = 60; # Immich alone holds ~19 idle (per-worker Prisma pools); 30 was saturating the pool
    };
  };

  # Crash recovery after the 2026-11-05 12:41 reset was still replaying WAL at
  # 100 s when nixpkgs' 120 s TimeoutSec killed it; each retry restarted the
  # redo from scratch until start-limit-hit. Sorted after TimeoutSec, so it wins.
  systemd.services.postgresql.serviceConfig.TimeoutStartSec = "15min";

  services.redis.servers.${redisName} = {
    enable = true;
    bind = redisHost;
    port = redisPort;
    # Each snapshot rewrites the whole DB: the default (every 5 min after 10 changes)
    # wrote 24 GB in 8 days. A crash loses at most an hour of cache and queued jobs.
    save = [
      [
        3600
        1
      ]
    ];

    # ── Memory tuning for 4 GiB RPi5 ──────────────────────────────────
    # Shared by Immich (DB 1), Dawarich (DB 3).
    # Cap memory to prevent unbounded growth; LRU evicts least-recently-used
    # keys across all DBs when the limit is hit.
    settings = {
      maxmemory = "128mb";
      maxmemory-policy = "allkeys-lru";
    };
  };

  # Export shared connection values so other modules reference them instead of hardcoding.
  _module.args = {
    inherit
      pgHost
      pgPort
      redisHost
      redisPort
      redisName
      ;
  };
}
