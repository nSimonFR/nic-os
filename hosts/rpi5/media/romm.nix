# hosts/rpi5/media/romm.nix
#
# RomM: the game library (ROMs, covers, per-machine collections), reachable from
# any browser. The ROMs live here on the SSD and are deliberately NOT backed up
# (owner's decision, 2026-12-23). The saves uploaded by Tender and the web player are,
# by romm-backup below.
#
# nixpkgs' module, from the nixpkgs-romm pin. nginx serves the pages and the
# downloads; everything behind /api sleeps when idle (socketActivate), so RomM
# costs no RAM outside of use. Awake: ~420 MiB with one web worker (measured
# with upstream's image, 2026-12-23). romm.slice caps the lot.
#
#   tailscale :3720 → nginx :13380 → wake-up proxy :13381 → RomM :13382
{
  config,
  inputs,
  pkgs,
  lib,
  ...
}:
let
  nginxPort = 13380;
  proxyPort = 13381;
  apiPort = 13382;
  redisPort = 6381; # 6379 is redis-shared

  envFile = "/run/romm-env/env";
  sso = config.nic.sso.clients.romm;
  publicUrl = config.nic.services.romm.public.publicUrl;

  workers = [
    "romm-worker"
    "romm-scan-worker"
    "romm-scheduler"
  ];

  writeEnv = pkgs.writeShellApplication {
    name = "romm-env";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
    ];
    text = ''
      umask 077
      # No secret, no start: with sign-in off and no account yet, RomM lets any
      # visitor create the admin.
      [ -s ${sso.secretFile} ] || {
        echo "no Pocket ID client secret yet" >&2
        exit 1
      }
      ryot() { grep -m1 "^$1=" /run/agenix/ryot-env | cut -d= -f2- | sed -E "s/^['\"]//; s/['\"]$//"; }
      {
        echo "OIDC_CLIENT_SECRET=$(cat ${sso.secretFile})"
        # Covers and descriptions come from IGDB, with Ryot's Twitch app.
        echo "IGDB_CLIENT_ID=$(ryot VIDEO_GAMES_TWITCH_CLIENT_ID)"
        echo "IGDB_CLIENT_SECRET=$(ryot VIDEO_GAMES_TWITCH_CLIENT_SECRET)"
        # SteamGridDB (covers) and RetroAchievements (achievements, progress).
        cat ${config.age.secrets.romm-metadata-env.path}
      } > ${envFile}
    '';
  };

  # The module's headers drop the port from Host and announce http, which is
  # wrong behind `tailscale serve` on :3720. A constant, not $http_host, which
  # the client controls and gixy fails the build on.
  wakingProxy = {
    proxyPass = lib.mkForce "http://127.0.0.1:${toString proxyPort}";
    recommendedProxySettings = lib.mkForce false;
    extraConfig = ''
      proxy_set_header Host ${lib.removePrefix "https://" publicUrl};
      proxy_set_header X-Real-IP $remote_addr;
      proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      proxy_set_header X-Forwarded-Proto https;
    '';
  };
in
{
  disabledModules = [ "services/web-apps/romm.nix" ];
  imports = [ "${inputs.nixpkgs-romm}/nixos/modules/services/web-apps/romm.nix" ];

  services.romm = {
    enable = true;
    package = inputs.nixpkgs-romm.legacyPackages.${pkgs.stdenv.hostPlatform.system}.romm;
    port = apiPort;
    redis.port = redisPort;
    watcher.enable = false; # one more process; the page has a scan button
    nginx.virtualHost = "romm";
    environmentFile = envFile;
    extraEnvironment = {
      ROMM_BASE_URL = publicUrl;
      ROMM_SESSION_SECURE_COOKIE = "true";
      TZ = config.time.timeZone;
      WEB_SERVER_CONCURRENCY = "1";
      SCAN_WORKERS = "1";
      OTEL_SDK_DISABLED = "true";

      # Metadata sources that need no key; the keyed ones are in romm-env.
      # Hasheous and Playmatch identify a game by its file's hash. LaunchBox
      # stays off: until RomM 5.5 it loads its whole catalogue into redis.
      HASHEOUS_API_ENABLED = "true";
      PLAYMATCH_API_ENABLED = "true";
      HLTB_API_ENABLED = "true";

      OIDC_ENABLED = "true";
      OIDC_AUTOLOGIN = "true";
      DISABLE_USERPASS_LOGIN = "true";
      DISABLE_SETUP_WIZARD = "true";
      OIDC_PROVIDER = "Pocket ID";
      OIDC_CLIENT_ID = "romm";
      OIDC_REDIRECT_URI = "${publicUrl}/api/oauth/openid";
      OIDC_SERVER_APPLICATION_URL = config.nic.sso.issuer;
      OIDC_CLAIM_ROLES = "groups"; # also the scope RomM asks for
      OIDC_ROLE_ADMIN = "admins";
      OIDC_ROLE_VIEWER = "family";
    };
  };

  nic.sso.clients.romm = {
    name = "RomM";
    callbackUrls = [ "${publicUrl}/api/oauth/openid" ];
    launchUrl = publicUrl;
    allowedGroups = [ "family" ]; # Alfie too
    secretGroup = "root"; # read by romm-env, as root
  };

  services.nginx.virtualHosts.romm = {
    listen = [
      {
        addr = "127.0.0.1";
        port = nginxPort;
        ssl = false;
      }
    ];
    locations = {
      "/api" = wakingProxy;
      "/openapi.json" = wakingProxy;
      "~ ^/(ws|netplay)" = wakingProxy;
    };
  };

  # RomM's job queue: noeviction (redis-shared evicts). Sleeps with RomM.
  services.redis.servers.romm.settings = {
    maxmemory = "64mb";
    maxmemory-policy = "noeviction";
  };

  # ROMs can also be dropped in over ssh: the default ACL keeps the folders RomM
  # creates writable by its group.
  users.users.nsimon.extraGroups = [ "romm" ];
  systemd.tmpfiles.settings."10-romm"."/var/lib/romm/library".d.mode = lib.mkForce "2770";
  systemd.tmpfiles.rules = [
    "d /var/lib/romm/library/roms 2770 romm romm -"
    "a+ /var/lib/romm/library/roms - - - - default:group:romm:rwx"
  ];

  systemd.slices.romm.sliceConfig.MemoryMax = "900M";

  systemd.services = {
    romm-env = {
      description = "RomM: secrets for its environment";
      after = [ "pocket-id-clients.service" ];
      wants = [ "pocket-id-clients.service" ];
      # No RemainAfterExit: written again at each wake, so a new secret is
      # picked up. The preserved directory keeps the file after the unit ends.
      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "romm-env";
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = "yes";
        ExecStart = lib.getExe writeEnv;
      };
    };

    redis-romm = {
      wantedBy = lib.mkForce [ ];
      unitConfig.StopWhenUnneeded = true;
    };

    romm = {
      after = [ "romm-env.service" ];
      requires = [ "romm-env.service" ];
      serviceConfig = {
        Slice = "romm.slice";
        TimeoutStartSec = "10min"; # the first start creates every table
      };
    };

    # Every player's saves and the cheats kept next to the games: the only backup of the
    # Deck's and beast's saves.
    romm-backup = {
      description = "RomM saves and cheats backup";
      startAt = "*-*-* 04:10:00";
      serviceConfig = {
        Type = "oneshot";
        User = "romm";
        RuntimeDirectory = "romm-backup";
      };
      script = ''
        set -euo pipefail
        OUT=/mnt/data/backups/romm
        cd /var/lib/romm
        tar="$OUT/romm-saves-$(${pkgs.coreutils}/bin/date +%F).tar"
        ${pkgs.findutils}/bin/find assets library -type f \( -path 'assets/*' -o -path '*/cheats/*' \) -print0 \
          > "$RUNTIME_DIRECTORY/files"
        # Exit 1: a save changed while it was read. The archive is still written.
        ${pkgs.gnutar}/bin/tar -cf "$tar" --null -T "$RUNTIME_DIRECTORY/files" || [ $? -eq 1 ]
        ${pkgs.findutils}/bin/find "$OUT" -name "romm-saves-*.tar" -mtime +7 -delete
      '';
    };

    # Cloud streaming needs a GPU host.
    romm-streaming-worker.enable = false;

    # The ready probe runs in ExecStartPre, which systemd's default 90 s would cut.
    romm-proxy.serviceConfig.TimeoutStartSec = "4min";
  }
  // lib.genAttrs workers (_: {
    # An active worker that requires RomM would keep it awake for good; partOf
    # (socketActivate) already stops them together.
    requires = lib.mkForce [ ];
    serviceConfig.Slice = "romm.slice";
  });

  services.socketActivate.romm = {
    enable = true;
    realUnit = "romm.service";
    listen = [ "127.0.0.1:${toString proxyPort}" ];
    backend = "127.0.0.1:${toString apiPort}";
    # A scan started from a tab that was then closed must get to finish.
    idleSec = 1800;
    readyProbe = {
      url = "http://127.0.0.1:${toString apiPort}/api/heartbeat";
      timeoutSec = 180;
    };
    workers = lib.genAttrs (map (w: "${w}.service") workers) (_: {
      policy = "sleepWith";
    });
  };

  nic.services.romm = {
    # The database holds the collections that say which machine gets which game.
    # The ROMs themselves: no backup, on purpose (see the header).
    backup = [
      "postgres"
      "unit"
    ];
    backupUnits = [ "romm-backup.service" ];
    postgresDatabases = [ "romm" ];
    appUnits = [ "romm.service" ] ++ map (w: "${w}.service") workers;

    public = {
      order = 280;
      port = 3720;
      backend = "http://127.0.0.1:${toString nginxPort}";
      funnel = false;
      authenticated = true;
      tile = {
        name = "RomM";
        icon = "romm.svg";
        group = "Docs & media";
        description = "Game library";
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/romm";
          refreshInterval = 3600000;
          mappings = [
            {
              field = "games";
              label = "Games";
              format = "number";
            }
            {
              field = "hours";
              label = "Hours played";
              format = "number";
              suffix = "h";
            }
            {
              field = "size";
              label = "Library";
              format = "bytes";
            }
          ];
        };
      };
    };
  };
}
