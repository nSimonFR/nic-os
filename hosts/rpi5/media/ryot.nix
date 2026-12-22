# hosts/rpi5/media/ryot.nix
#
# Ryot V11 — the TypeScript rewrite (IgnisDa/ryot#1832, unreleased), run from the
# official arm64 image pinned by digest, inside systemd-nspawn. There is no
# container runtime on the Pi; nspawn runs the unpacked rootfs directly.
#
# Pinned on purpose: until the release, upstream regenerates its single Drizzle
# migration baseline (2026-10-18, 2026-10-24), so a V2 database cannot follow a
# newer pre-release image. Do not bump `image` until V11 ships.
#
# Fallback: the V1 database `ryot` is left untouched at cutover. `ryot-seed`
# copies it into `ryotv2` once, before V2's first start, and V2's startup
# migration converts that copy. Rolling back = revert this file (ryot-nix is
# still imported, just disabled) and V1 resumes on its own database.
#
# Sleeps when idle: 127.0.0.1:13350 is a socket-activated proxy that wakes the
# container (a cold start measured ~95 s on 2026-11-11) and stops it after 10 min
# without a connection. Clients must outwait that (nicos_scripts.ryot.RYOT_WAKE_TIMEOUT).
#
# Tailnet-only on :3710. The client bundle hard-codes root paths (/assets,
# /api/auth, /oauth/login), so the /ryot/ sub-path V1 used on the 443 mux
# cannot work with a prebuilt image.
#
# The app runs as the image's uid 1001 (host: nsimon), confined to the
# container's mount and PID namespaces.
{
  config,
  pkgs,
  lib,
  pgHost,
  pgPort,
  ...
}:
let
  port = 13350; # socket-activated proxy, 127.0.0.1 only
  backendPort = 13351; # V2 binds 0.0.0.0; reachable on lo + tailscale0 only
  redisPort = 6380;
  stateDir = "/var/lib/ryot-v2";
  envFile = "/run/ryot-v2/env";

  # no-renovate: the tag is a PR build, not a release.
  image = pkgs.dockerTools.pullImage {
    imageName = "ignisda/ryot";
    imageDigest = "sha256:7e817e1399b53515240de4d124fea401e970481d66f933d666b6ab84b44a392e";
    hash = "sha256-CbAToWxUT1SaKNj12Rmqm23LR8wcRXb8Fv4Kd6Ps1UA=";
    finalImageName = "ignisda/ryot";
    finalImageTag = "pr-1832-7fc54de";
    os = "linux";
    arch = "arm64";
  };

  publicUrl = config.nic.services.ryot.public.publicUrl;

  # Unpacked as root so the setuid sandbox launcher and its root-owned trusted
  # paths survive; the Nix store can hold neither.
  prepareRootfs = pkgs.writeShellApplication {
    name = "ryot-v2-prepare-rootfs";
    runtimeInputs = [
      pkgs.skopeo
      pkgs.umoci
      pkgs.coreutils
    ];
    text = ''
      marker=${stateDir}/rootfs.source
      if [ "$(cat "$marker" 2>/dev/null)" != "${image}" ]; then
        tmp=$(mktemp -d ${stateDir}/unpack.XXXXXX)
        skopeo --insecure-policy copy docker-archive:${image} "oci:$tmp/oci:img"
        umoci unpack --image "$tmp/oci:img" "$tmp/bundle"
        rm -rf ${stateDir}/rootfs
        mv "$tmp/bundle/rootfs" ${stateDir}/rootfs
        rm -rf "$tmp"
        echo "${image}" > "$marker"
      fi
      install -d -o 1001 -g 1001 -m 0750 ${stateDir}/storage
    '';
  };

  # Secrets go through a root-only file bound into the container, not
  # --setenv, which would put them on the command line.
  writeEnv = pkgs.writeShellApplication {
    name = "ryot-v2-env";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
    ];
    text = ''
      umask 077
      v1() { grep -m1 "^$1=" /run/agenix/ryot-env | cut -d= -f2- | sed -E "s/^['\"]//; s/['\"]$//"; }
      q() { jq -rn --arg k "$1" --arg v "$2" '"\($k)=\($v | @sh)"'; }
      pw=$(jq -rn --rawfile p /run/agenix/ryot-pg-password '$p | rtrimstr("\n") | @uri')
      {
        q DATABASE_URL "postgres://ryot:$pw@${pgHost}:${toString pgPort}/ryotv2"
        q SERVER_ADMIN_ACCESS_TOKEN "$(v1 SERVER_ADMIN_ACCESS_TOKEN)"
        q RYOT_PLUGIN__RYOT__MEDIA__TMDB_ACCESS_TOKEN "$(v1 MOVIES_AND_SHOWS_TMDB_ACCESS_TOKEN)"
        q RYOT_PLUGIN__RYOT__MEDIA__SPOTIFY_CLIENT_ID "$(v1 MUSIC_SPOTIFY_CLIENT_ID)"
        q RYOT_PLUGIN__RYOT__MEDIA__SPOTIFY_CLIENT_SECRET "$(v1 MUSIC_SPOTIFY_CLIENT_SECRET)"
        q RYOT_PLUGIN__RYOT__MEDIA__TWITCH_CLIENT_ID "$(v1 VIDEO_GAMES_TWITCH_CLIENT_ID)"
        q RYOT_PLUGIN__RYOT__MEDIA__TWITCH_CLIENT_SECRET "$(v1 VIDEO_GAMES_TWITCH_CLIENT_SECRET)"
        # Optional: without it Ryot starts with password login only.
        oidc=$(cat ${config.nic.sso.clients.ryot.secretFile} 2>/dev/null || true)
        if [ -n "$oidc" ]; then
          q SERVER_OIDC_CLIENT_SECRET "$oidc"
          q SERVER_OIDC_ISSUER_URL "${config.nic.sso.issuer}"
          q SERVER_OIDC_CLIENT_ID ryot
        fi
      } > ${envFile}
    '';
  };

  # One-time copy of V1 into ryotv2, built under a temporary name and renamed in
  # one step, so a failed copy never leaves a half-filled ryotv2 that later
  # starts would skip. Extensions are created as postgres first; ryot can't.
  seed = pkgs.writeShellApplication {
    name = "ryot-v2-seed";
    runtimeInputs = [
      config.services.postgresql.package
      pkgs.gnugrep
    ];
    text = ''
      sql() { psql -X -q "$@"; }
      if sql -Atc "select 1 from pg_database where datname = 'ryotv2'" | grep -q 1; then
        exit 0
      fi
      sql -c "drop database if exists ryotv2_seed"
      sql -c "create database ryotv2_seed owner ryot"
      sql -d ryotv2_seed -c 'create extension if not exists "uuid-ossp"' -c 'create extension if not exists pg_trgm'
      { echo 'SET ROLE ryot;'; pg_dump --no-owner --no-acl --exclude-extension='*' ryot; } \
        | sql -v ON_ERROR_STOP=1 --single-transaction -d ryotv2_seed
      sql -c "alter database ryotv2_seed rename to ryotv2"
    '';
  };

  # SANDBOX_IMPORT_CONCURRENCY=1 gives provider imports a single slot, freed when
  # the import's workflow completes. If the sandbox dies under it (OOM kill,
  # reboot), it never completes and every later import stays queued. An import
  # takes seconds, so a slot held for 30 min is dead.
  releaseImportSlot = pkgs.writeShellApplication {
    name = "ryot-release-import-slot";
    runtimeInputs = [
      config.services.postgresql.package
      pkgs.util-linux
    ];
    text = ''
      runuser -u postgres -- psql -X -q -d ryotv2 -c \
        "delete from provider_import_admission where status = 'running' and admitted_at < now() - interval '30 minutes'"
    '';
  };

  # V11's artifact retention job clears `sandbox_script_id` in batches,
  # oldest `artifacts_expire_at` first, through an index on that column alone:
  # each batch walked the ~135k runs already cleared (734 ms, 137k buffers,
  # ~1 GiB, for 100 runs) and 13.5k were pending, so every wake re-read the
  # table batch after batch and was idle-stopped before catching up (Ryot was
  # >98 % of Postgres reads, 2026-12-08). Indexing only the uncleared runs
  # makes a batch 0.3 ms. Before Ryot starts, so no lock meets a query; the
  # table is absent on a fresh install (`-`: ignored), V11 makes it.
  #
  # Drain the expired run history. V11 keeps runs 30 days
  # (AUTOMATIONS_HISTORY_RETENTION_DAYS) but deletes only 100 per frequent-cron
  # pass, so the 2026-10/11 import left 145k expired runs that a sleeping Ryot
  # never caught up on. The table's size is what made each wake read ~10 GiB:
  # the script-liveness check (`exists (… automation_run r where
  # r.sandbox_script_id = s.id or (r.plugin_revision_id = … and …))`, inside an
  # OR, so one SubPlan per sandbox script) seq-scans it once per script, 241
  # times, whatever the indexes or random_page_cost. Same predicate as V11's
  # deleteExpired, in batches, at most 50k runs per start; attempts cascade.
  # Upstream: IgnisDa/ryot#1902.
  #
  # random_page_cost 1.1: the database is on the SSD (the default 4 assumes a
  # spinning disk). It did not change the liveness plan above.
  dbTuning = pkgs.writeShellApplication {
    name = "ryot-db-tuning";
    runtimeInputs = [
      config.services.postgresql.package
      pkgs.util-linux
      pkgs.coreutils
    ];
    text = ''
      runuser -u postgres -- psql -X -q -d ryotv2 -c \
        "create index if not exists nic_automation_run_artifact_pending_idx on automation_run (artifacts_expire_at, id) where sandbox_script_id is not null and next_attempt_at is null"
      runuser -u postgres -- psql -X -q -d ryotv2 -c \
        "alter database ryotv2 set random_page_cost = 1.1"
      expired="queued_at <= now() - interval '30 days' and artifacts_expire_at <= now() and next_attempt_at is null and status not in ('queued', 'running')"
      for _ in $(seq 10); do
        n=$(runuser -u postgres -- psql -X -q -At -d ryotv2 -c \
          "with d as (delete from automation_run where id in (select id from automation_run where $expired order by queued_at, id limit 5000) and $expired returning 1) select count(*) from d")
        echo "deleted $n expired automation runs"
        [ "$n" -lt 5000 ] && break
      done
    '';
  };

  # nspawn mounts a fresh /run, so the sandbox lock the image's provision step
  # created at build time has to be recreated before dropping to uid 1001.
  inner = lib.concatStringsSep " && " [
    "install -d -o root -g root -m 0700 /run/ryot-sandboxd"
    "install -o root -g root -m 0600 /dev/null /run/ryot-sandboxd/.lock"
    "set -a"
    ". /etc/ryot.env"
    "set +a"
    "exec /usr/bin/setpriv --reuid=1001 --regid=1001 --clear-groups /usr/local/bin/bun run dist/main.js"
  ];
in
{
  # Shared by V1 (rollback source) and V2: same role and password.
  nic.pgRole.ryot = {
    db = "ryot";
    user = "ryot";
    passwordFile = "/run/agenix/ryot-pg-password";
    privateUsers = false;
  };

  # V1 stays importable for rollback; nothing of it runs.
  services.ryot.enable = false;

  # Dedicated Redis: V2's job queue (BullMQ) needs noeviction, and the shared
  # instance runs allkeys-lru (databases.nix).
  services.redis.servers.ryot-v2 = {
    enable = true;
    bind = "127.0.0.1";
    port = redisPort;
    settings = {
      # 64mb filled up on 2026-11-02 (~5k Spotify imports: 31k sandbox recovery
      # keys) and noeviction then failed every API-key check → 401s.
      maxmemory = "256mb";
      maxmemory-policy = "noeviction";
    };
  };

  systemd.services.ryot-seed = {
    description = "Ryot V2: one-time copy of the V1 database";
    after = [
      "postgresql.service"
      "ryot-pg-setup.service"
    ];
    requires = [
      "postgresql.service"
      "ryot-pg-setup.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "postgres";
      ExecStart = lib.getExe seed;
    };
  };

  nic.sso.clients.ryot = {
    name = "Ryot";
    callbackUrls = [ "${publicUrl}/api/auth/callback/oidc" ]; # the redirect_uri V11 sends
    launchUrl = publicUrl;
    secretGroup = "root"; # read by the root ExecStartPre (writeEnv)
  };

  systemd.services.ryot = {
    description = "Ryot V11 (pinned pre-release image in systemd-nspawn)";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "ryot-seed.service"
      "redis-ryot-v2.service"
      "pocket-id-clients.service"
    ];
    wants = [
      "network-online.target"
      "pocket-id-clients.service"
    ];
    requires = [
      "ryot-seed.service"
      "redis-ryot-v2.service"
    ];
    serviceConfig = {
      StateDirectory = "ryot-v2";
      RuntimeDirectory = "ryot-v2";
      RuntimeDirectoryMode = "0700";
      ExecStartPre = [
        (lib.getExe prepareRootfs)
        (lib.getExe writeEnv)
        "-${lib.getExe releaseImportSlot}"
        "-${lib.getExe dbTuning}"
      ];
      ExecStart = lib.escapeShellArgs [
        "${config.systemd.package}/bin/systemd-nspawn"
        "--quiet"
        "--register=no"
        "--keep-unit"
        # Defaults to the directory name ("rootfs"), which another nspawn
        # container can share: "Mount point …/unix-export/rootfs exists already".
        "--machine=ryot"
        "--directory=${stateDir}/rootfs"
        "--chdir=/home/ryot"
        "--bind-ro=${envFile}:/etc/ryot.env"
        "--bind=${stateDir}/storage:/home/ryot/storage"
        "--setenv=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        "--setenv=HOME=/home/ryot"
        "--setenv=NODE_ENV=production"
        "--setenv=PORT=${toString backendPort}"
        "--setenv=REDIS_URL=redis://127.0.0.1:${toString redisPort}/0"
        "--setenv=FRONTEND_URL=${publicUrl}"
        "--setenv=USERS_ALLOW_REGISTRATION=false"
        # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix): issuer, id
        # and secret come from the env file. Ryot never links by email: an existing account gets
        # its `account` row (provider oidc, the Pocket ID sub) added once by hand.
        "--setenv=FRONTEND_OIDC_BUTTON_LABEL=Pocket ID"
        "--setenv=DISABLE_TELEMETRY=true"
        "--setenv=FILE_STORAGE_LOCAL_DIR=/home/ryot/storage"
        "--setenv=FILE_STORAGE_LOCAL_TEMP_DIR=/home/ryot/tmp"
        "--setenv=SANDBOX_WORKER_CONCURRENCY=1"
        "--setenv=SANDBOX_IMPORT_CONCURRENCY=1"
        "/bin/sh"
        "-c"
        inner
      ];
      KillMode = "mixed";
      # nspawn exits 1 when stopped, so every idle stop left the unit failed and
      # tripped systemd-failed-alert. Restart=always still restarts a real crash.
      SuccessExitStatus = [ 1 ];
      Restart = "always";
      RestartSec = 15;
      # First start runs the V1→V2 conversion (~70 s here) before listening.
      TimeoutStartSec = "10min";
    };
  };

  services.socketActivate.ryot = {
    enable = true;
    realUnit = "ryot.service";
    listen = [ "127.0.0.1:${toString port}" ];
    backend = "127.0.0.1:${toString backendPort}";
    readyProbe = {
      url = "http://127.0.0.1:${toString backendPort}/api/system/health";
      # nspawn + bun boot under memory pressure took ~95 s; 60 s is too short.
      timeoutSec = 180;
    };
  };

  # V2 mints API keys only for a signed-in user and V1 keys don't migrate, so
  # this gives the account a password and writes a key for the local services
  # (connectors, Agent Vault). The password lands in
  # ${stateDir}/secrets/password for the user's own sign-in.
  users.groups.ryot-api = { };
  systemd.tmpfiles.rules = [ "d ${stateDir}/secrets 0750 root ryot-api -" ];

  systemd.services.ryot-bootstrap = {
    description = "Ryot V2: ensure an API key for local services";
    wantedBy = [ "ryot.service" ];
    after = [ "ryot.service" ];
    bindsTo = [ "ryot.service" ];
    environment = {
      # The backend, not the proxy: a proxy connection would keep Ryot awake.
      RYOT_URL = "http://127.0.0.1:${toString backendPort}";
      RYOT_FRONTEND_URL = publicUrl;
      SECRETS_DIR = "${stateDir}/secrets";
    };
    path = [
      pkgs.util-linux
      config.services.postgresql.package
    ];
    serviceConfig = {
      # No RemainAfterExit: an active unit bound to ryot.service would count as
      # needing it, and StopWhenUnneeded would never put Ryot to sleep.
      Type = "oneshot";
      EnvironmentFile = envFile; # SERVER_ADMIN_ACCESS_TOKEN
      ExecStart = "${pkgs.nicos-scripts}/bin/ryot-bootstrap";
    };
  };

  # The broker's bootstrap reads the key only at start (optional credFile).
  systemd.paths.ryot-api-key = {
    wantedBy = [ "paths.target" ];
    pathConfig.PathChanged = "${stateDir}/secrets/api-key";
  };
  systemd.services.ryot-api-key = {
    description = "Reload Ryot key consumers after a new key";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${config.systemd.package}/bin/systemctl try-restart agent-vault-bootstrap.service onecli-bootstrap.service";
    };
  };

  nic.services.ryot = {
    backup = [ "postgres" ];
    # `ryot` stays backed up while it is the rollback source.
    postgresDatabases = [
      "ryotv2"
      "ryot"
    ];
    appUnits = [ "ryot.service" ];

    public = {
      order = 120;
      port = 3710;
      backend = "http://127.0.0.1:${toString port}";
      funnel = false;
      authenticated = true;
      tile = {
        name = "Ryot";
        icon = "ryot.svg";
        group = "Life";
        description = "Media & life tracker";
        # homepage-stats reads ryotv2 directly; see RYOT_MEDIA_HOURS_SQL.
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/ryot";
          refreshInterval = 3600000;
          mappings = [
            {
              field = "seen";
              label = "Media seen";
              format = "number";
            }
            {
              field = "hours";
              label = "Hours seen";
              format = "number";
              suffix = "h";
            }
            {
              field = "workouts";
              label = "Workouts";
              format = "number";
            }
          ];
        };
      };
    };
  };
}
