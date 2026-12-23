# hosts/rpi5/media/romm.nix
#
# RomM: the game library (ROMs, covers, per-machine collections), reachable from
# any browser. The ROMs live here on the SSD and are deliberately NOT backed up
# (owner's decision, 2026-12-23); saves never pass through RomM, each player
# machine keeps and backs up its own.
#
# The official image, run in systemd-nspawn like Ryot (no container runtime on
# the Pi). Unlike Ryot it stays out of the Nix store: romm-image pulls it on the
# Pi, straight from the registry, at idle priority. A ~2 GiB store path once
# reset the Pi during a deploy, and it would eat the Cachix quota.
#
# Sleeps when idle behind socketActivate: 0 RAM outside of use, ~420 MiB awake
# (one web worker, trial on beast 2026-12-23). MemoryMax protects the rest.
{
  config,
  pkgs,
  lib,
  pgHost,
  pgPort,
  ...
}:
let
  port = 13380; # socket-activated proxy, 127.0.0.1 only
  nginxPort = 13381; # the image's nginx; binds 0.0.0.0, the firewall keeps the LAN out
  gunicornPort = 13382; # behind that nginx
  # The image's own cache cannot move off 6379 (its readiness check hard-codes
  # it), which is redis-shared's port here.
  redisPort = 6381;

  stateDir = "/var/lib/romm";
  envFile = "/run/romm/env";
  imageUid = "1000"; # `romm` in the image; no such uid on the host

  # renovate: datasource=docker depName=rommapp/romm
  version = "5.5.2";
  rootfs = "${stateDir}/rootfs-${version}";

  publicUrl = config.nic.services.romm.public.publicUrl;

  # `.ready` is written last, so an interrupted pull starts over.
  fetchImage = pkgs.writeShellApplication {
    name = "romm-fetch-image";
    runtimeInputs = [
      pkgs.skopeo
      pkgs.umoci
      pkgs.coreutils
    ];
    text = ''
      [ -e ${rootfs}.ready ] && exit 0
      rm -rf ${stateDir}/unpack.* ${rootfs}
      tmp=$(mktemp -d ${stateDir}/unpack.XXXXXX)
      skopeo --insecure-policy --tmpdir "$tmp" copy \
        docker://docker.io/rommapp/romm:${version} "oci:$tmp/oci:img"
      umoci unpack --image "$tmp/oci:img" "$tmp/bundle"
      mv "$tmp/bundle/rootfs" ${rootfs}
      rm -rf "$tmp"
      touch ${rootfs}.ready
    '';
  };

  # /tmp is the rootfs' own disk folder, not a tmpfs (SYSTEMD_NSPAWN_TMPFS_TMP):
  # nginx spools whole uploads there, and a 4 GB game would not fit in RAM.
  prepare = pkgs.writeShellApplication {
    name = "romm-prepare";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.acl
    ];
    text = ''
      find ${stateDir} -maxdepth 1 -name 'rootfs-*' \
        ! -name 'rootfs-${version}' ! -name 'rootfs-${version}.ready' -exec rm -rf {} +
      find ${rootfs}/tmp -mindepth 1 -delete
      for d in resources assets config sync; do
        install -d -o ${imageUid} -g ${imageUid} -m 0750 ${stateDir}/data/$d
      done
      # ROMs can also be dropped in over ssh: the default ACL keeps the platform
      # folders RomM creates writable by `users`.
      install -d -o ${imageUid} -g users -m 2775 \
        ${stateDir}/data/library ${stateDir}/data/library/roms
      setfacl -d -m g:users:rwx ${stateDir}/data/library ${stateDir}/data/library/roms
    '';
  };

  # Secrets go through a root-only file bound into the container, not
  # --setenv, which would put them on the command line.
  writeEnv = pkgs.writeShellApplication {
    name = "romm-env";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
    ];
    text = ''
      umask 077
      [ -s ${config.nic.sso.clients.romm.secretFile} ] || {
        echo "no Pocket ID client secret yet" >&2
        exit 1
      }
      ryot() { grep -m1 "^$1=" /run/agenix/ryot-env | cut -d= -f2- | sed -E "s/^['\"]//; s/['\"]$//"; }
      q() { jq -rn --arg k "$1" --arg v "$2" '"\($k)=\($v | @sh)"'; }
      {
        q DB_PASSWD "$(cat /run/agenix/romm-pg-password)"
        q ROMM_AUTH_SECRET_KEY "$(cat /run/agenix/romm-auth-secret)"
        # Covers and descriptions come from IGDB, with Ryot's Twitch app.
        q IGDB_CLIENT_ID "$(ryot VIDEO_GAMES_TWITCH_CLIENT_ID)"
        q IGDB_CLIENT_SECRET "$(ryot VIDEO_GAMES_TWITCH_CLIENT_SECRET)"
        # No secret, no start: with sign-in off and no account yet, RomM lets
        # any visitor create the admin.
        q OIDC_CLIENT_SECRET "$(cat ${config.nic.sso.clients.romm.secretFile})"
      } > ${envFile}
    '';
  };

  environment = {
    # What the image's own config sets; nspawn does not read it.
    PATH = "/src/.venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    PYTHONPATH = "/backend";
    PYTHONUNBUFFERED = "1";
    PYTHONDONTWRITEBYTECODE = "1";
    S6_BEHAVIOUR_IF_STAGE2_FAILS = "2"; # exit when a start step fails, so systemd retries
    S6_SERVICES_GRACETIME = "10000";
    S6_KILL_GRACETIME = "5000";

    TZ = config.time.timeZone;
    ROMM_BASE_URL = publicUrl;
    ROMM_PORT = toString nginxPort;
    DEV_PORT = toString gunicornPort;
    ROMM_SESSION_SECURE_COOKIE = "true";
    ROMM_DB_DRIVER = "postgresql";
    DB_HOST = pgHost;
    DB_PORT = toString pgPort;
    DB_NAME = "romm";
    DB_USER = "romm";
    REDIS_HOST = "127.0.0.1";
    REDIS_PORT = toString redisPort;

    WEB_SERVER_CONCURRENCY = "1";
    SCAN_WORKERS = "1";
    OTEL_SDK_DISABLED = "true";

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
in
{
  nic.pgRole.romm = {
    db = "romm";
    user = "romm";
    passwordFile = "/run/agenix/romm-pg-password";
    privateUsers = false;
    restartTriggers = [ config.age.secrets.romm-pg-password.file ];
  };

  # RomM's job queue, so noeviction (redis-shared evicts). Sleeps with RomM.
  services.redis.servers.romm = {
    enable = true;
    bind = "127.0.0.1";
    port = redisPort;
    settings = {
      maxmemory = "64mb";
      maxmemory-policy = "noeviction";
    };
  };
  systemd.services.redis-romm = {
    wantedBy = lib.mkForce [ ];
    unitConfig.StopWhenUnneeded = true;
  };

  nic.sso.clients.romm = {
    name = "RomM";
    callbackUrls = [ "${publicUrl}/api/oauth/openid" ];
    launchUrl = publicUrl;
    allowedGroups = [ "family" ]; # Alfie too
    secretGroup = "root"; # read by the root ExecStartPre (writeEnv)
  };

  systemd.services.romm-image = {
    description = "RomM: pull and unpack the pinned image";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "romm";
      ExecStart = lib.getExe fetchImage;
      TimeoutStartSec = "1h";
      Nice = 19;
      IOSchedulingClass = "idle";
      MemoryMax = "400M";
    };
  };
  # Ahead of the first visit, and without holding up the deploy.
  systemd.timers.romm-image = {
    description = "RomM: pull a newly pinned image shortly after a deploy";
    wantedBy = [ "timers.target" ];
    timerConfig.OnActiveSec = "2min";
    # A new version must re-arm it: nothing else in the timer changes.
    restartTriggers = [ version ];
  };

  systemd.services.romm = {
    description = "RomM (official image in systemd-nspawn)";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "romm-image.service"
      "romm-pg-setup.service"
      "redis-romm.service"
      "pocket-id-clients.service"
    ];
    wants = [
      "network-online.target"
      "pocket-id-clients.service"
    ];
    requires = [
      "romm-image.service"
      "romm-pg-setup.service"
      "redis-romm.service"
    ];
    # Restarting during a deploy would make it wait for the image pull. The new
    # version starts at the next wake.
    restartIfChanged = false;
    environment.SYSTEMD_NSPAWN_TMPFS_TMP = "0";
    serviceConfig = {
      StateDirectory = "romm";
      RuntimeDirectory = "romm";
      RuntimeDirectoryMode = "0700";
      ExecStartPre = [
        (lib.getExe prepare)
        (lib.getExe writeEnv)
      ];
      ExecStart = lib.escapeShellArgs (
        [
          "${config.systemd.package}/bin/systemd-nspawn"
          "--quiet"
          "--register=no"
          "--keep-unit"
          "--machine=romm"
          "--directory=${rootfs}"
          "--chdir=/romm"
          "--bind-ro=${envFile}:/etc/romm.env"
          # One mount for the whole tree: RomM hard-links between its folders.
          "--bind=${stateDir}/data:/romm"
        ]
        ++ lib.mapAttrsToList (k: v: "--setenv=${k}=${v}") environment
        ++ [
          "/bin/sh"
          "-c"
          "set -a && . /etc/romm.env && set +a && exec /docker-entrypoint.sh /init"
        ]
      );
      KillMode = "mixed";
      # nspawn exits 1 when stopped (see ryot.nix); Restart=always still covers
      # a real crash.
      SuccessExitStatus = [ 1 ];
      Restart = "always";
      RestartSec = 15;
      TimeoutStartSec = "10min"; # deleting the previous image can be slow
      MemoryMax = "900M";
    };
  };

  services.socketActivate.romm = {
    enable = true;
    realUnit = "romm.service";
    listen = [ "127.0.0.1:${toString port}" ];
    backend = "127.0.0.1:${toString nginxPort}";
    # A scan started from a tab that was then closed must get to finish.
    idleSec = 1800;
    readyProbe = {
      url = "http://127.0.0.1:${toString nginxPort}/api/heartbeat";
      timeoutSec = 180;
    };
  };

  # The probe runs in ExecStartPre, which systemd's default 90 s would cut.
  systemd.services.romm-proxy.serviceConfig.TimeoutStartSec = "4min";

  nic.services.romm = {
    # The database holds the collections that say which machine gets which game.
    # The ROMs themselves: no backup, on purpose (see the header).
    backup = [ "postgres" ];
    postgresDatabases = [ "romm" ];
    appUnits = [ "romm.service" ];

    public = {
      order = 280;
      port = 3720;
      backend = "http://127.0.0.1:${toString port}";
      funnel = false;
      authenticated = true;
      tile = {
        name = "RomM";
        icon = "romm.svg";
        group = "Docs & media";
        description = "Game library";
      };
    };
  };
}
