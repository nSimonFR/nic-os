# hosts/rpi5/security/onecli.nix
#
# OneCLI — credential gateway: agents hold placeholders, the gateway sets the real
# header or query parameter on requests to the hosts in `brokered`.
#
#   agent ── :10254 onecli-router (tinyproxy, password) ─┬─ brokered host → :10255 onecli-gateway
#                                                        └─ any other host → straight out
#
# The router exists because the gateway replaces the 401/403 body of every host it has
# no key for, which breaks clients that read it (Claude's token refresh, T3).
#
# The API (:10256) runs only while onecli-bootstrap applies this file; the gateway
# reads Postgres itself. No dashboard.
#
# State is derived: secrets are generated on the box, and the bootstrap rebuilds the
# vault from agenix. To start over: empty /var/lib/onecli, then restart onecli-secrets,
# onecli-migrate and onecli-bootstrap.
{
  config,
  lib,
  pkgs,
  tileStat,
  ...
}:
let
  gateway = pkgs.callPackage ../../../pkgs/services/onecli/gateway.nix { };
  api = pkgs.callPackage ../../../pkgs/services/onecli/api.nix { };
  stateDir = "/var/lib/onecli";
  agentDir = "/var/lib/onecli-agent";
  routerPort = 10254;
  gatewayPort = 10255;
  apiPort = 10256;
  apiUrl = "http://127.0.0.1:${toString apiPort}";

  service = name: host: key: inject: {
    inherit
      name
      host
      key
      inject
      ;
  };
  header = headerName: { inherit headerName; };
  param = paramName: { inherit paramName; };
  authorization = valueFormat: {
    headerName = "Authorization";
    inherit valueFormat;
  };
  bearer = authorization "Bearer {value}";
  # A loopback service under its *.home.arpa alias (networking.hosts below).
  local =
    alias: key: inject:
    service alias "${alias}.home.arpa" key inject // { plainHttp = true; };
  # Every git on the box takes this route, with or without proxy.env.
  git =
    name: host: inject:
    service name host "GITHUB_AI_TOKEN" inject // { git = true; };

  # One key per host: two on the same host are ambiguous. Hence one alias per Reactive
  # Resume account, and a session of its own for the second Linear key.
  brokered = [
    (service "tavily" "api.tavily.com" "TAVILY_API_KEY" bearer)
    (service "google-places" "places.googleapis.com" "GOOGLE_PLACES_API_KEY" (header "x-goog-api-key"))
    # The Maps web services (geocoding, directions) read only `?key=`.
    (service "google-maps" "maps.googleapis.com" "GOOGLE_PLACES_API_KEY" (param "key"))
    (service "gemini" "generativelanguage.googleapis.com" "GEMINI_API_KEY" (header "x-goog-api-key"))
    (service "serpapi" "serpapi.com" "SERPAPI_API_KEY" (param "api_key"))
    (service "linear" "api.linear.app" "LINEAR_KEY" (header "Authorization"))
    (
      service "linear-trusk" "api.linear.app" "LINEAR_KEY_TRUSK" (header "Authorization")
      // {
        session = "linear-trusk";
      }
    )
    (service "typesafe" "api.typesafe.ai" "TYPESAFE_API_KEY" bearer)
    (local "ha" "HA_TOKEN" bearer)
    (local "dawarich" "DAWARICH_API_KEY" bearer)
    (local "ryot" "RYOT_API_KEY" (header "x-api-key"))
    (local "immich" "IMMICH_API_KEY" (header "x-api-key"))
    (local "rxresume-nico" "RXRESUME_API_KEY" (header "x-api-key"))
    (local "rxresume-alfie" "RXRESUME_ALFIE_API_KEY" (header "x-api-key"))
    (local "sure" "SURE_API_KEY" (header "x-api-key"))
    (git "github-api" "api.github.com" bearer)
    (git "github-uploads" "uploads.github.com" bearer)
    (git "github-git" "github.com" (authorization "Basic {value}") // { basicUser = "x-access-token"; })
    # nSimonFR's inbox, for the daily GitHub digest. The token can do more,
    # so the path stays exact: OneCLI matches before `..` is resolved, and any wildcard
    # would hand the token to every endpoint.
    (
      service "github-nsimonfr" "api.github.com" "GITHUB_NSIMONFR_TOKEN" bearer
      // {
        session = "github-nsimonfr";
        path = "/notifications";
      }
    )
    # Deploy status and logs by UUID: /api/v1/deploy/{deployment,logs}/<uuid>.
    (service "cachix" "app.cachix.org" "CACHIX_ACTIVATE_TOKEN" bearer)
  ];
  credFiles = {
    IMMICH_API_KEY = config.age.secrets.immich-api-key.path;
    RXRESUME_API_KEY = config.age.secrets.rxresume-api-key.path;
    RXRESUME_ALFIE_API_KEY = config.age.secrets.rxresume-alfie-api-key.path;
    SURE_API_KEY = config.age.secrets.sure-journal-api-key.path;
    SERPAPI_API_KEY = config.age.secrets.serpapi-api-key.path;
    # Minted by ryot-bootstrap (ryot.nix), which re-runs onecli-bootstrap on a new key.
    RYOT_API_KEY = "-/var/lib/ryot-v2/secrets/api-key";
    GITHUB_AI_TOKEN = config.age.secrets.github-ai-token.path;
    GITHUB_NSIMONFR_TOKEN = config.age.secrets.forgejo-github-mirror-token.path;
    CACHIX_ACTIVATE_TOKEN = config.age.secrets.cachix-activate-token.path;
  };
  routerConf = pkgs.writeText "onecli-router.conf" ''
    Port ${toString routerPort}
    Listen 127.0.0.1
    # Idle seconds: agents hold streams and websockets open for long.
    Timeout 3600
    MaxClients 1024
    LogLevel Warning
    DisableViaHeader Yes
  '';

  psql = "${config.services.postgresql.package}/bin/psql -X -d onecli";

  bootstrapConfig = pkgs.writeText "onecli-bootstrap.json" (
    builtins.toJSON {
      addr = apiUrl;
      gateway = "127.0.0.1:${toString gatewayPort}";
      router = "127.0.0.1:${toString routerPort}";
      state_dir = stateDir;
      router_conf = routerConf;
      out_dir = agentDir;
      creds_file = config.age.secrets.agent-brokered-env.path;
      cred_files = credFiles;
      system_ca_bundle = "/etc/ssl/certs/ca-certificates.crt";
      services = brokered;
      # Telegram is Hermes' lifeline; .ts.net covers Aperture (the LLM path).
      # Entire's Go binaries reject the gateway's CA bundle.
      no_proxy = "localhost,127.0.0.1,::1,api.telegram.org,.ts.net,.entire.io,.entire.com";
    }
  );

  environment = {
    NODE_ENV = "production";
    HOME = "/tmp";
    # Peer auth over the socket: the role is the unit's user.
    DATABASE_URL = "postgresql://onecli@localhost/onecli?host=/run/postgresql";
    INTERNAL_API_URL = apiUrl;
    API_INTERNAL_URL = apiUrl;
    GATEWAY_INTERNAL_URL = "http://127.0.0.1:${toString gatewayPort}";
    ONECLI_EXTERNAL_URL = apiUrl;
    GATEWAY_ALLOW_PRIVATE_DESTINATIONS = "*.home.arpa";
  };

  # Upstream's image as the unit's root: its binaries are musl builds.
  inImage = root: {
    User = "onecli";
    Group = "onecli";
    EnvironmentFile = "${stateDir}/env";
    RootDirectory = root;
    MountAPIVFS = true;
    BindReadOnlyPaths = [
      "/etc/hosts"
      "/etc/resolv.conf"
      "/run/postgresql"
    ];
    BindPaths = [ stateDir ];
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectSystem = "strict";
    ReadWritePaths = [ stateDir ];
    ProtectHome = true;
    NoNewPrivileges = true;
    CapabilityBoundingSet = "";
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
      "AF_UNIX"
    ];
  };
in
{
  assertions = [
    {
      assertion = gateway.version == api.version;
      message = "OneCLI: gateway ${gateway.version} and API ${api.version} share one database schema; bump both.";
    }
  ];

  networking.hosts."127.0.0.1" = map (s: s.host) (lib.filter (s: s.plainHttp or false) brokered);

  users.users.onecli = {
    isSystemUser = true;
    group = "onecli";
  };
  users.groups.onecli = { };
  nic.pgRole.onecli = {
    db = "onecli";
    user = "onecli";
    privateUsers = false;
  };

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0700 onecli onecli -"
    "d ${agentDir} 0700 nsimon users -"
  ];

  # Keys that encrypt and sign OneCLI's own rows: written once, and a new set empties
  # the database it could not read.
  systemd.services.onecli-secrets = {
    description = "OneCLI: generate its own secrets";
    after = [ "onecli-pg-setup.service" ];
    requires = [ "onecli-pg-setup.service" ];
    unitConfig.ConditionPathExists = "!${stateDir}/env";
    serviceConfig = {
      Type = "oneshot";
      User = "onecli";
      UMask = "0077";
    };
    script = ''
      set -e
      key() { ${pkgs.coreutils}/bin/head -c 32 /dev/urandom | ${pkgs.coreutils}/bin/base64 -w0; }
      for name in BETTER_AUTH_SECRET SECRET_ENCRYPTION_KEY GATEWAY_INTERNAL_SECRET CREDENTIAL_PEPPER_SECRET; do
        echo "$name=$(key)"
      done > ${stateDir}/env.tmp
      ${psql} -v ON_ERROR_STOP=1 -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public'
      ${pkgs.coreutils}/bin/mv ${stateDir}/env.tmp ${stateDir}/env
    '';
  };

  systemd.services.onecli-migrate = {
    description = "OneCLI: database migrations";
    after = [
      "onecli-pg-setup.service"
      "onecli-secrets.service"
    ];
    requires = [
      "onecli-pg-setup.service"
      "onecli-secrets.service"
    ];
    inherit environment;
    serviceConfig = inImage api // {
      Type = "oneshot";
      RemainAfterExit = true;
      WorkingDirectory = "/app";
      ExecStart = "/usr/local/bin/node node_modules/prisma/build/index.js migrate deploy --schema prisma/schema.prisma";
    };
  };

  systemd.services.onecli-gateway = {
    description = "OneCLI credential gateway";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "onecli-migrate.service"
    ];
    wants = [ "network-online.target" ];
    requires = [ "onecli-migrate.service" ];
    environment = environment // {
      RUST_LOG = "warn";
    };
    serviceConfig = inImage gateway // {
      ExecStart = "/usr/local/bin/onecli-gateway --port ${toString gatewayPort} --data-dir ${stateDir}";
      Restart = "always";
      RestartSec = "5";
      MemoryMax = "256M";
    };
  };

  # Started and stopped by onecli-bootstrap.
  systemd.services.onecli-api = {
    description = "OneCLI API";
    after = [ "onecli-migrate.service" ];
    requires = [ "onecli-migrate.service" ];
    environment = environment // {
      PORT = toString apiPort;
    };
    serviceConfig = inImage api // {
      WorkingDirectory = "/app";
      ExecStart = "/usr/local/bin/node apps/api-server/dist/index.mjs";
      MemoryMax = "400M";
    };
  };

  # Root: reads the brokered keys, writes the router's and the agents' files.
  systemd.services.onecli-bootstrap = {
    description = "OneCLI: apply keys, sessions, routes and the agents' proxy env";
    wantedBy = [ "multi-user.target" ];
    after = [ "onecli-gateway.service" ];
    requires = [ "onecli-gateway.service" ];
    # A re-encrypted secret is a new store path, so a rotated key re-applies.
    restartTriggers = [
      config.age.secrets.agent-brokered-env.file
      config.age.secrets.github-ai-token.file
      config.age.secrets.forgejo-github-mirror-token.file
      config.age.secrets.cachix-activate-token.file
      config.age.secrets.immich-api-key.file
      config.age.secrets.rxresume-api-key.file
      config.age.secrets.rxresume-alfie-api-key.file
      config.age.secrets.sure-journal-api-key.file
      config.age.secrets.serpapi-api-key.file
      bootstrapConfig
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStartPre = "${pkgs.systemd}/bin/systemctl start onecli-api.service";
      ExecStart = "${pkgs.nicos-scripts}/bin/onecli-bootstrap ${bootstrapConfig}";
      ExecStartPost = "${pkgs.systemd}/bin/systemctl stop onecli-api.service";
      # Reached when ExecStart fails.
      ExecStopPost = "${pkgs.systemd}/bin/systemctl stop onecli-api.service";
    };
  };

  systemd.services.onecli-router = {
    description = "Agents' HTTP proxy: brokered hosts through OneCLI, the rest direct";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    # Written by the bootstrap, which then restarts this unit.
    unitConfig.ConditionPathExists = "${stateDir}/tinyproxy.conf";
    serviceConfig = {
      DynamicUser = true;
      LoadCredential = "conf:${stateDir}/tinyproxy.conf";
      ExecStart = "${pkgs.tinyproxy}/bin/tinyproxy -d -c \${CREDENTIALS_DIRECTORY}/conf";
      Restart = "always";
      RestartSec = "2";
      CapabilityBoundingSet = "";
    };
  };

  # Hermes reads proxy.env only at start; bootstrap rewrites it only on change.
  systemd.paths.onecli-hermes-restart = {
    wantedBy = [ "paths.target" ];
    pathConfig.PathChanged = "${agentDir}/proxy.env";
  };
  systemd.services.onecli-hermes-restart = {
    description = "Restart Hermes onto a new OneCLI proxy env";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.systemd}/bin/systemctl --user -M nsimon@ restart hermes.service";
    };
  };

  # Upstream never prunes its request log.
  systemd.services.onecli-prune = {
    description = "OneCLI: drop request logs older than 3 days";
    startAt = "daily";
    after = [ "postgresql.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "onecli";
      ExecStart = ''${psql} -c "DELETE FROM request_logs WHERE created_at < now() - interval '3 days'"'';
    };
  };

  nic.externalTiles = [
    {
      order = 345;
      tile = {
        name = "OneCLI";
        icon = "mdi-shield-key";
        group = "Home & system";
        description = "Agents' API keys";
        stats = {
          key = "onecli";
          refresh = 300000;
          fields = [
            (tileStat "brokered" "Keys used" "text")
            (tileStat "errors" "Errors" "text")
            (tileStat "credentials" "Credentials" "number")
          ];
        };
      };
    }
  ];

  nic.services.onecli = {
    backup = [ "none" ];
    backupNote = "derived: onecli-bootstrap rebuilds the vault from agenix and this module; only the request log is lost";
  };
}
