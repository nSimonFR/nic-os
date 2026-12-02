{
  config,
  pkgs,
  lib,
  unstablePkgs,
  redisHost,
  redisPort,
  beastHost,
  immichVersion,
  ...
}:
let
  # externalPort: where mobile/web clients reach Immich (Tailscale Funnel
  # terminates :10000 → http://127.0.0.1:2283). backendPort: where Immich
  # actually binds, behind the socket-activate proxy.
  externalPort = 2283;
  backendPort = 2284;
  origin = config.nic.services.immich.public.publicUrl;
in
{
  services.immich = {
    enable = true;
    package = unstablePkgs.immich;
    port = backendPort;
    host = "127.0.0.1";
    mediaLocation = "/mnt/data/immich";

    # No local ML: inference runs on beast's GPU (hosts/beast/immich-ml.nix). The
    # rpi5's CPU could only run the tiny default CLIP; beast runs the largest
    # model. Trade-off: when beast is offline, new photos aren't embedded until
    # it returns (recovered via a "Missing" Smart-Search reprocess). Search over
    # already-embedded photos is unaffected.
    machine-learning.enable = false;

    # Point the server at beast's ML over the tailnet (MagicDNS name, not a raw
    # 100.x IP — see beastHost in flake.nix) and pin the models declaratively.
    # settings != null makes these read-only in the admin UI. Changing
    # clip.modelName forces a one-time full-library re-embed on beast.
    settings.machineLearning = {
      enabled = true;
      urls = [ "http://${beastHost}:3003" ];
      clip = {
        enabled = true;
        modelName = "ViT-H-14-378-quickgelu__dfn5b"; # largest CLIP (quality ~0.83)
      };
      facialRecognition = {
        enabled = true;
        modelName = "buffalo_l";
      };
    };

    # One job per queue. The defaults run up to 5 at once; with beast's ML back the
    # backlog (faces, CLIP embeddings, thumbnails) hit the 4 GB Pi all at once and the
    # watchdog reset it five times on 2026-12-01 (psi-oom stopping immich-server, the
    # stop hanging under thrash). Slower, but it finishes. Every key of the 3.4 schema.
    settings.job =
      lib.genAttrs
        [
          "backgroundTask"
          "editor"
          "faceDetection"
          "integrityCheck"
          "library"
          "metadataExtraction"
          "migration"
          "notifications"
          "ocr"
          "search"
          "sidecar"
          "smartSearch"
          "thumbnailGeneration"
          "videoConversion"
          "workflow"
        ]
        (_: {
          concurrency = 1;
        });

    # SSO through Pocket ID (hosts/rpi5/security/pocket-id.nix). The first
    # OAuth login links the Immich account with the same email; nobody new is
    # created. Password login stays on as the fallback.
    settings.oauth = {
      enabled = true;
      issuerUrl = config.nic.sso.issuer;
      clientId = "immich";
      clientSecret._secret = config.nic.sso.clients.immich.secretFile;
      autoRegister = false;
      buttonText = "Login with Pocket ID";
      accountManagementUrl = "${config.nic.sso.issuer}/settings/account";
    };

    # External workflow plugins (IMMICH_ALLOW_EXTERNAL_PLUGINS + the install
    # folder) are switched on from immich-clip.nix, which owns the one plugin we
    # ship. `environment` merges across modules, so nothing about it lives here.

    # Use the shared Redis (databases.nix) on DB 1 via TCP instead of a
    # dedicated redis-immich instance. Saves ~7 MB RAM + one systemd unit.
    redis = {
      enable = false;
      host = redisHost;
      port = redisPort;
    };
    environment.REDIS_DBINDEX = "1";
    # The module hardcodes this to localhost:3003 (no mkDefault); force it to
    # beast so the server never falls back to a now-nonexistent local ML.
    # Belt-and-suspenders alongside settings.machineLearning.urls above.
    environment.IMMICH_MACHINE_LEARNING_URL = lib.mkForce "http://${beastHost}:3003";
  };

  # Version lock-step guard: beast's ML worker (hosts/beast/immich-ml.nix) must run
  # the same Immich version as this server. Both derive from the shared
  # immichVersion (flake.nix); assert the local package agrees so a bad pin
  # fails the build instead of breaking ML at runtime.
  assertions = [
    {
      assertion = unstablePkgs.immich.version == immichVersion;
      message =
        "rpi5 immich (${unstablePkgs.immich.version}) != shared immichVersion "
        + "(${immichVersion}); keep flake.nix immichVersion in sync with nixpkgs-unstable.";
    }
  ];

  # Ensure Immich starts after HDD is mounted.
  nic.sso.clients.immich = {
    name = "Immich";
    allowedGroups = [ "family" ]; # Alfie too
    callbackUrls = [
      "${origin}/auth/login"
      "${origin}/user-settings"
      "app.immich:///oauth-callback"
    ];
    launchUrl = origin;
    secretGroup = "immich";
  };

  # ~700 MiB awake and socket-activated: a stall stops it, the next request wakes it.
  nic.psiOom.shed = [ "immich-server.service" ];

  systemd.services.immich-server = {
    # pocket-id-clients writes the OAuth client secret read at start.
    after = [
      "mnt-data.mount"
      "pocket-id-clients.service"
    ];
    wants = [
      "mnt-data.mount"
      "pocket-id-clients.service"
    ];
    environment.MALLOC_ARENA_MAX = "2";
    serviceConfig = {
      ExecStartPre = [
        "+${pkgs.coreutils}/bin/chown immich:immich /mnt/data/immich"
      ];
      # NestJS module init has a brief spike past steady-state RSS; the
      # extra headroom prevents the cgroup OOMing the process mid-boot
      # (cold-start now happens per socket-activate wake, not just at boot).
      MemoryMax = "768M";
    };
  };

  systemd.tmpfiles.rules = [
    "d /mnt/data/immich 0750 immich immich -"
    # SSD-backed dirs for fast access (bind-mounted from /var/lib/immich)
    "d /var/lib/immich/thumbs 0750 immich immich -"
    "d /var/lib/immich/encoded-video 0750 immich immich -"
    "d /var/lib/immich/profile 0750 immich immich -"
    "d /var/lib/immich/backups 0750 immich immich -"
  ];

  # Read-only ACL for nsimon on the admin library, so ~/Cloud/PHOTOS (a symlink in
  # Nextcloud's files dir, mounted on the Mac) lists. Hourly, and only on inodes
  # whose ctime moved since the last run: files moved in from upload/ don't inherit
  # the default ACL, and a full -R pass would bump every ctime and make restic
  # re-read all 37 GB.
  systemd.services.immich-library-acl = {
    description = "Grant nsimon read access to the Immich admin library";
    after = [ "mnt-data.mount" ];
    serviceConfig.Type = "oneshot";
    script =
      let
        acl = pkgs.writeShellApplication {
          name = "immich-library-acl";
          runtimeInputs = [
            pkgs.acl
            pkgs.findutils
            pkgs.coreutils
          ];
          text = ''
            lib=/mnt/data/immich/library/admin
            stamp=/var/lib/immich/.nsimon-acl-stamp
            setfacl -m u:nsimon:--x /mnt/data/immich /mnt/data/immich/library
            newer=()
            [ -e "$stamp" ] && newer=(-cnewer "$stamp")
            find "$lib" "''${newer[@]}" -type d -exec setfacl -m u:nsimon:r-x,d:u:nsimon:r-x {} +
            find "$lib" "''${newer[@]}" -type f -exec setfacl -m u:nsimon:r-- {} +
            # Stamped after: setfacl itself bumps ctime.
            touch "$stamp"
          '';
        };
      in
      "${acl}/bin/immich-library-acl";
  };
  systemd.timers.immich-library-acl = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "1h";
    };
  };

  # Bind SSD dirs into the HDD mediaLocation so immich finds them there.
  # library + upload stay on HDD; thumbs, encoded-video, profile, backups on SSD.
  systemd.mounts =
    map
      (sub: {
        where = "/mnt/data/immich/${sub}";
        what = "/var/lib/immich/${sub}";
        type = "none";
        options = "bind";
        wantedBy = [ "local-fs.target" ];
      })
      [
        "thumbs"
        "encoded-video"
        "profile"
        "backups"
      ];

  # ── Socket-activated idle sleep (hosts/rpi5/lib/socket-activate.nix) ──────────
  # Immich is the first Funnel-exposed service in the socket-activate set:
  # idleSec=1800 (not 600) dampens wake noise from public bot probes hitting
  # the :10000 funnel URL. There is no local ML worker to sleep with anymore
  # (ML runs on beast) — the API tier sleeps on its own. BullMQ jobs queue in
  # Redis and resume on wake. @nestjs/schedule cron ticks that fall in the
  # asleep window are simply missed — no catch-up on wake: no memory was
  # generated after 2026-10-14. immich-nightly-wake below keeps the 03:00
  # NightlyJobs tick (memories, cleanups, DB dump) inside a waking window.
  services.socketActivate.immich = {
    enable = true;
    realUnit = "immich-server.service";
    listen = [ "127.0.0.1:${toString externalPort}" ];
    backend = "127.0.0.1:${toString backendPort}";
    idleSec = 1800;
    readyProbe = {
      url = "http://127.0.0.1:${toString backendPort}/api/server/ping";
      expectStatus = 200;
      timeoutSec = 60;
    };
  };

  # Wake through the socket at 02:55; idleSec keeps the server up past
  # nightlyTasks.startTime (03:00, Immich's default).
  systemd.services.immich-nightly-wake = {
    description = "Wake Immich before its 03:00 nightly jobs";
    serviceConfig.Type = "oneshot";
    script = ''
      ${pkgs.curl}/bin/curl -fsS -o /dev/null --max-time 300 --retry 5 --retry-delay 10 \
        --retry-all-errors http://127.0.0.1:${toString externalPort}/api/server/ping
    '';
  };
  systemd.timers.immich-nightly-wake = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 02:55:00";
      Persistent = false;
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  # library + upload live on the HDD under /mnt/data/immich, so restic covers
  # the photos directly.
  #
  # The database is a different story, and it took a 34-day outage to notice.
  # Immich's own nightly dump goes to /mnt/data/immich/backups, which is a bind
  # mount of the SSD — restic's --one-file-system (storj-backup.nix) does not
  # cross it, so those dumps never leave the machine. That job had ALSO been
  # failing every night since 2026-07-09 (pg_dump denied on postgres-owned tables
  # left behind by a face re-merge), and Immich's own job-queue counter reported
  # `backupDatabase: failed 0` throughout.
  #
  # So the photos were covered and the database that indexes them was not, by two
  # independent failures at once. `postgres` here puts it in
  # services.postgresqlBackup, whose dumps land on the HDD and DO reach Storj —
  # a path that does not depend on Immich's own job working, or on anyone
  # noticing that it has stopped.
  nic.services.immich = {
    backup = [
      "mnt-data"
      "postgres"
    ];
    postgresDatabases = [ "immich" ];
    appUnits = [ "immich-server.service" ];

    public = {
      order = 60;
      port = 10000;
      backend = "http://127.0.0.1:2283";
      funnel = true;
      authenticated = true;
      tile = {
        name = "Immich";
        icon = "immich.svg";
        group = "Docs & media";
        description = "Photo management";
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/immich";
          refreshInterval = 3600000;
          mappings = [
            {
              field = "photos";
              label = "Photos";
              format = "number";
            }
            {
              field = "videos";
              label = "Videos";
              format = "number";
            }
            {
              field = "usage";
              label = "Storage";
              format = "bytes";
            }
          ];
        };
      };
    };
  };
}
