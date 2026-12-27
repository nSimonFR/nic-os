# mautrix bridges, one per network, all on Tuwunel (tuwunel.nix). Not the nixpkgs
# modules: they cover 4 of these 7, each with its own token handling, and assume
# Synapse.
#
#   matrix-appservices-setup  root oneshot before Tuwunel: mints each bridge's
#                             appservice tokens once, writes the registrations.
#   mautrix-<name>            the bridge; config rendered at every start, tokens
#                             envsubst'd in so they stay out of the store.
#
# Always on (each holds its network's connection), capped with GOMEMLIMIT so the
# Go heap stays small rather than relying on a cgroup cap. State in Postgres
# over peer auth, dumped by postgresqlBackup. Login: `login` in the bot's DM.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (config.nic.messaging) serverName homeserverPort appserviceDir;
  owner = "@nico:${serverName}";
  serverRe = lib.escapeRegex serverName;

  goolm = p: p.override { withGoolm = true; };
  # Upstream release binaries (pkgs/services/mautrix-bridge.nix). One fetchurl per
  # bridge so Renovate bumps the version and scripts/nix-fix-hashes.py its hash.
  release =
    repo: version: src:
    pkgs.callPackage ../../../pkgs/services/mautrix-bridge.nix { inherit repo version src; };
  # renovate: datasource=github-releases depName=mautrix/meta extractVersion=^v(?<version>.+)$
  instagramVersion = "0.2612.0";
  instagramSrc = pkgs.fetchurl {
    name = "mautrix-instagram-${instagramVersion}-arm64";
    url = "https://github.com/mautrix/meta/releases/download/v${instagramVersion}/mautrix-instagram-arm64";
    hash = "sha256-PIdEJHTbsa5Kc3+GX2hDMgvZb/+NvW1Whyqtj4bNwqI=";
  };
  # renovate: datasource=github-releases depName=mautrix/discord extractVersion=^v(?<version>.+)$
  discordVersion = "0.7.7";
  discordSrc = pkgs.fetchurl {
    name = "mautrix-discord-${discordVersion}-arm64";
    url = "https://github.com/mautrix/discord/releases/download/v${discordVersion}/mautrix-discord-arm64";
    hash = "sha256-AzwRW35c0xsVWiQuw3KwqGKWK6pUAWkNsuD6lnaJuck=";
  };
  # renovate: datasource=github-releases depName=mautrix/telegram extractVersion=^v(?<version>.+)$
  telegramVersion = "0.2612.0";
  telegramSrc = pkgs.fetchurl {
    name = "mautrix-telegram-${telegramVersion}-arm64";
    url = "https://github.com/mautrix/telegram/releases/download/v${telegramVersion}/mautrix-telegram-arm64";
    hash = "sha256-NLjOHbOImxqwt/jSHoZ2vw4OPTkDdgFJouC2j4T2j/A=";
  };
  # renovate: datasource=github-releases depName=mautrix/linkedin extractVersion=^v(?<version>.+)$
  linkedinVersion = "0.2611.0";
  linkedinSrc = pkgs.fetchurl {
    name = "mautrix-linkedin-${linkedinVersion}-arm64";
    url = "https://github.com/mautrix/linkedin/releases/download/v${linkedinVersion}/mautrix-linkedin-arm64";
    hash = "sha256-YeFLwCXUXN+i6ATx8b8VIc2MNeyXTw6P+48fTPpOOv8=";
  };
  # renovate: datasource=github-releases depName=mautrix/twitter extractVersion=^v(?<version>.+)$
  twitterVersion = "0.2612.0";
  twitterSrc = pkgs.fetchurl {
    name = "mautrix-twitter-${twitterVersion}-arm64";
    url = "https://github.com/mautrix/twitter/releases/download/v${twitterVersion}/mautrix-twitter-arm64";
    hash = "sha256-x8s/y7nb9w6lWhMPkQ79kms/ZLDTx1PHz2wEw8a6ozc=";
  };

  steamBridge = pkgs.callPackage ../../../pkgs/services/matrix-steam-bridge.nix { };

  # port: the bridge's appservice listener, loopback.
  bridges = {
    whatsapp = {
      package = goolm pkgs.mautrix-whatsapp;
      port = 29318;
      # Full sync pulls years of history into Postgres on first login.
      network.history_sync.request_full_sync = false;
    };
    signal = {
      package = goolm pkgs.mautrix-signal;
      port = 29328;
    };
    # Messenger only: Instagram left this binary in v26.08.
    meta = {
      package = goolm pkgs.mautrix-meta;
      port = 29319;
    };
    # Built from mautrix/meta, released as its own binary; nixpkgs lacks it.
    instagram = {
      package = (release "meta" instagramVersion instagramSrc).override {
        releaseBinary = "mautrix-instagram";
      };
      port = 29342;
    };
    slack = {
      package = goolm pkgs.mautrix-slack;
      port = 29335;
    };
    telegram = {
      package = release "telegram" telegramVersion telegramSrc;
      port = 29317;
      # TELEGRAM_API_ID / TELEGRAM_API_HASH, from https://my.telegram.org/apps.
      environmentFile = "/run/agenix/mautrix-telegram-env";
      # Skipped (not failed) while the secret holds no api_id.
      skipUnlessSet = "TELEGRAM_API_ID";
      network = {
        api_id = "$TELEGRAM_API_ID";
        api_hash = "$TELEGRAM_API_HASH";
      };
    };
    linkedin = {
      package = release "linkedin" linkedinVersion linkedinSrc;
      port = 29341;
    };
    twitter = {
      package = release "twitter" twitterVersion twitterSrc;
      port = 29327;
    };
    # Community bridge (not mautrix): a Go half plus a C# gRPC service it spawns
    # from steam_bridge_path. The service binds 0.0.0.0:50051 (hardcoded, firewalled
    # off); idle RSS measured 66 MB on 2026-11-18.
    steam = {
      package = steamBridge;
      port = 29344;
      network.steam_bridge_path = stateDir "steam";
      # The bridge runs `<path>/steamkit-service` with cwd there: keep it writable.
      preStart = "ln -sfn ${steamBridge.steamkit-service}/bin/steamkit-service ${stateDir "steam"}/steamkit-service";
    };
    # Pre-bridgev2 (bridgev2 is only on an unreleased branch): older config
    # layout. nixpkgs' build needs the insecure-flagged libolm; upstream's is static.
    discord = {
      package = release "discord" discordVersion discordSrc;
      port = 29334;
      legacy = true;
      # Go collects every 2 min even when idle, which pulled this heap back out of
      # zram each time (66 GB in 8 days). GOGC=off leaves GC to the limit alone; the
      # other bridges' heaps are too small to swap, and would grow up to it.
      environment = {
        GOGC = "off";
        GOMEMLIMIT = "64MiB";
      };
    };
  };

  # Bridges that run on another host (iMessage needs a Mac): no unit, database or
  # port here, only the registration. Their tokens are an agenix file the other
  # host holds too, instead of the ones minted below.
  remoteBridges = {
    imessage = {
      url =
        let
          mac = import ../../../shared/nbookpro-tailnet.nix;
        in
        "http://${mac.ip}:${toString mac.serve.mautrix-imessage.port}";
      tokensFile = config.age.secrets.mautrix-imessage-tokens.path;
    };
  };

  stateDir = name: "/var/lib/mautrix-${name}";
  dbName = name: "mautrix-${name}";
  database = name: {
    type = "postgres";
    uri = "postgres:///${dbName name}?host=/run/postgresql";
    max_open_conns = 2;
    max_idle_conns = 1;
  };

  # Double puppeting: a url-less appservice owning only @nico, so the bridges
  # (and the messaging MCP) act as Nico without his password.
  doublePuppetDir = "/var/lib/matrix-doublepuppet"; # appserviceDir is closed to the MCP
  doublePuppetEnv = "${doublePuppetDir}/doublepuppet.env";
  doublePuppetSecret = "as_token:$DOUBLEPUPPET_TOKEN";

  appserviceRegistration = name: url: {
    id = name;
    inherit url;
    as_token = "$AS_TOKEN";
    hs_token = "$HS_TOKEN";
    sender_localpart = "${name}bot";
    rate_limited = false;
    namespaces.users = [
      {
        regex = "^@${name}bot:${serverRe}$";
        exclusive = true;
      }
      {
        regex = "^@${name}_.*:${serverRe}$";
        exclusive = true;
      }
    ];
    receive_ephemeral = true;
  };

  registrations = {
    doublepuppet = {
      id = "doublepuppet";
      url = null;
      as_token = "$DOUBLEPUPPET_TOKEN";
      hs_token = "$DOUBLEPUPPET_HS_TOKEN";
      sender_localpart = "doublepuppet";
      rate_limited = false;
      namespaces.users = [
        {
          regex = "^${lib.escapeRegex owner}$";
          exclusive = false;
        }
      ];
    };
  }
  // lib.mapAttrs (name: b: appserviceRegistration name "http://127.0.0.1:${toString b.port}") bridges
  # A remote bridge logs in as Nico with its own token (`login_shared_secret:
  # appservice`; the doublepuppet token lives only on this host), so its
  # registration also covers @nico, shared with the other registrations.
  // lib.mapAttrs (
    name: b:
    let
      reg = appserviceRegistration name b.url;
    in
    reg
    // {
      namespaces.users = reg.namespaces.users ++ [
        {
          regex = "^${lib.escapeRegex owner}$";
          exclusive = false;
        }
      ];
    }
  ) remoteBridges;

  bridgeConfig =
    name: b:
    let
      common = {
        homeserver = {
          address = "http://127.0.0.1:${toString homeserverPort}";
          domain = serverName;
        };
        appservice = {
          address = "http://127.0.0.1:${toString b.port}";
          hostname = "127.0.0.1";
          inherit (b) port;
          id = name;
          bot.username = "${name}bot";
          as_token = "$AS_TOKEN";
          hs_token = "$HS_TOKEN";
        };
        logging = {
          min_level = "info";
          writers = [
            {
              type = "stdout";
              format = "pretty";
            }
          ];
        };
      };
    in
    lib.recursiveUpdate common (
      if b.legacy or false then
        {
          appservice.database = database name;
          bridge = {
            username_template = "${name}_{{.}}";
            permissions.${owner} = "admin";
            login_shared_secret_map.${serverName} = doublePuppetSecret;
          };
        }
      else
        {
          appservice.username_template = "${name}_{{.}}";
          database = database name;
          bridge = {
            permissions.${owner} = "admin";
            personal_filtering_spaces = true;
          };
          double_puppet.secrets.${serverName} = doublePuppetSecret;
          encryption.allow = false;
          provisioning.shared_secret = "disable";
          backfill = {
            enabled = true;
            max_initial_messages = 50;
          };
          network = b.network or { };
        }
    );

  yaml = (pkgs.formats.yaml { }).generate;
  registrationFiles = lib.mapAttrs (name: r: yaml "${name}-registration.yaml" r) registrations;
  render = "${pkgs.envsubst}/bin/envsubst";

  bridgeUnit =
    name: b:
    let
      cfgFile = yaml "mautrix-${name}.yaml" (bridgeConfig name b);
      dir = stateDir name;
    in
    {
      description = "mautrix-${name} bridge";
      wantedBy = [ "multi-user.target" ];
      after = [
        "tuwunel.service"
        "postgresql-setup.service"
        "matrix-appservices-setup.service"
      ];
      requires = [ "matrix-appservices-setup.service" ];
      wants = [ "tuwunel.service" ];
      path = [ pkgs.ffmpeg-headless ]; # voice notes and stickers
      environment = {
        GOMEMLIMIT = "40MiB";
      }
      // b.environment or { };
      restartTriggers = [ cfgFile ];
      serviceConfig = {
        User = "mautrix-${name}";
        Group = "mautrix-${name}";
        StateDirectory = "mautrix-${name}";
        StateDirectoryMode = "0750";
        EnvironmentFile = [ "${dir}/env" ] ++ lib.optional (b ? environmentFile) b.environmentFile;
        WorkingDirectory = dir;
        UMask = "0077";
        # $$: a single $ would be expanded by systemd itself.
        ExecCondition = lib.optional (
          b ? skipUnlessSet
        ) "${pkgs.bash}/bin/sh -c '[ -n \"$$${b.skipUnlessSet}\" ] && [ \"$$${b.skipUnlessSet}\" != 0 ]'";
        ExecStartPre = [
          "${render} -i ${cfgFile} -o ${dir}/config.yaml"
        ]
        ++ lib.optional (b ? preStart) "${pkgs.runtimeShell} -c '${b.preStart}'";
        ExecStart = "${lib.getExe b.package} -c ${dir}/config.yaml -r ${dir}/registration.yaml";
        Restart = "always";
        RestartSec = "30s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
      };
    };

  # Per bridge: tokens minted once, then its registration in appserviceDir (for
  # Tuwunel) and in its own dir, plus an env file with its and the DP token.
  setupBridge = name: _: ''
    dir=${stateDir name}
    install -d -m 0750 -o mautrix-${name} -g mautrix-${name} "$dir"
    [ -s "$dir/tokens.env" ] || printf 'AS_TOKEN=%s\nHS_TOKEN=%s\n' "$(rand)" "$(rand)" > "$dir/tokens.env"
    cat "$dir/tokens.env" ${doublePuppetEnv} > "$dir/env"
    (set -a; . "$dir/tokens.env"; ${render} -i ${registrationFiles.${name}} -o ${appserviceDir}/${name}.yaml)
    install -m 0400 -o mautrix-${name} ${appserviceDir}/${name}.yaml "$dir/registration.yaml"
    chown mautrix-${name} "$dir/tokens.env" "$dir/env"
  '';

  # Non-fatal: a missing token file must not keep Tuwunel and the local bridges down.
  setupRemote = name: b: ''
    (set -a; . ${b.tokensFile} || exit 1; ${render} -i ${registrationFiles.${name}} -o ${appserviceDir}/${name}.yaml) \
      || echo "matrix-appservices-setup: no registration for ${name}" >&2
  '';
in
{
  users.users = lib.mapAttrs' (
    name: _:
    lib.nameValuePair "mautrix-${name}" {
      isSystemUser = true;
      group = "mautrix-${name}";
      home = stateDir name;
    }
  ) bridges;
  users.groups = lib.mapAttrs' (name: _: lib.nameValuePair "mautrix-${name}" { }) bridges // {
    # The messaging MCP (messaging-mcp.nix) reads the double-puppet token.
    matrix-mcp = { };
  };

  services.postgresql = {
    ensureDatabases = map dbName (lib.attrNames bridges);
    ensureUsers = map (name: {
      name = dbName name;
      ensureDBOwnership = true;
    }) (lib.attrNames bridges);
  };

  systemd.services =
    lib.mapAttrs' (name: b: lib.nameValuePair "mautrix-${name}" (bridgeUnit name b)) bridges
    // {
      matrix-appservices-setup = {
        description = "Matrix appservice tokens and registrations";
        # Rotating a remote bridge's shared tokens re-renders its registration.
        restartTriggers = [ config.age.secrets.mautrix-imessage-tokens.file ];
        wantedBy = [ "multi-user.target" ];
        before = [ "tuwunel.service" ];
        requiredBy = [ "tuwunel.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          UMask = "0077";
        };
        path = [ pkgs.openssl ];
        script = ''
          set -eu
          rand() { openssl rand -hex 32; }
          install -d -m 0750 -g matrix-mcp ${doublePuppetDir}
          [ -s ${doublePuppetEnv} ] || printf 'DOUBLEPUPPET_TOKEN=%s\nDOUBLEPUPPET_HS_TOKEN=%s\n' "$(rand)" "$(rand)" > ${doublePuppetEnv}
          chgrp matrix-mcp ${doublePuppetEnv}
          chmod 0440 ${doublePuppetEnv}
          # This script is the only writer: drop what a removed bridge left, since
          # Tuwunel loads every file here and would keep its URL and tokens.
          for f in ${appserviceDir}/*.yaml; do
            case "$(basename "$f" .yaml)" in
              ${lib.concatStringsSep "|" (lib.attrNames registrationFiles)}) ;;
              *) rm -f "$f" ;;
            esac
          done
          (set -a; . ${doublePuppetEnv}; ${render} -i ${registrationFiles.doublepuppet} -o ${appserviceDir}/doublepuppet.yaml)
          ${lib.concatStrings (lib.mapAttrsToList setupBridge bridges)}
          ${lib.concatStrings (lib.mapAttrsToList setupRemote remoteBridges)}
          chgrp matrix-appservices ${appserviceDir}/*.yaml
          chmod 0640 ${appserviceDir}/*.yaml
        '';
      };
      # A registration is only read at start.
      tuwunel.restartTriggers = lib.attrValues registrationFiles ++ [
        config.age.secrets.mautrix-imessage-tokens.file
      ];
    };

  nic.services.matrix-bridges = {
    backup = [ "postgres" ];
    postgresDatabases = map dbName (lib.attrNames bridges);
  };
}
