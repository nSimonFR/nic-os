# hosts/rpi5/lib/mcp-server.nix
#
# `nic.mcpServers.<name>`: one Streamable HTTP MCP server for Aperture
# (aperture-sync.nix), as `<name>-mcp.service` behind a socket-activate proxy
# (0 at rest), published on the tailnet only.
#
# With `token = true` it requires a bearer, generated once into
# /var/lib/mcp-tokens/<name> by mcp-tokens.service, loaded as credential
# `token`, and handed to Aperture as <NAME>_MCP_TOKEN.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nic.mcpServers;
  tokenDir = "/var/lib/mcp-tokens";

  serverModule = lib.types.submodule (
    { config, ... }:
    {
      options = {
        description = lib.mkOption { type = lib.types.str; };
        command = lib.mkOption {
          type = lib.types.str;
          description = "The unit's ExecStart; must listen on 127.0.0.1:internalPort.";
        };
        internalPort = lib.mkOption { type = lib.types.port; };
        proxyPort = lib.mkOption { type = lib.types.port; };
        publicPort = lib.mkOption { type = lib.types.port; };
        order = lib.mkOption {
          type = lib.types.int;
          description = "`nic.services.*.public.order`.";
        };
        token = lib.mkOption {
          type = lib.types.bool;
          default = false;
        };
        authenticated = lib.mkOption {
          type = lib.types.bool;
          default = config.token;
          description = "false only for a server of public data.";
        };
        units = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Units it requires and starts after.";
        };
        environment = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
        };
        serviceConfig = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
          description = "Merged into the hardened default serviceConfig.";
        };
        readyProbe = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
          description = "Overrides for the socket-activate probe of /health.";
        };
        backup = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ "none" ];
        };
        backupNote = lib.mkOption { type = lib.types.str; };
      };
    }
  );

  units = lib.mapAttrs' (name: s: lib.nameValuePair "${name}-mcp" (s // { inherit name; })) cfg;
in
{
  options.nic.mcpServers = lib.mkOption {
    type = lib.types.attrsOf serverModule;
    default = { };
  };

  options.nic.mcpTokens = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    description = ''
      Names mcp-tokens.service generates a bearer for. The servers with
      `token = true` are added by themselves.
    '';
  };

  config = {
    nic.mcpTokens = lib.attrNames (lib.filterAttrs (_: s: s.token) cfg);

    systemd.services =
      lib.mapAttrs (
        _: s:
        let
          deps = s.units ++ lib.optional s.token "mcp-tokens.service";
        in
        {
          inherit (s) description environment;
          after = [ "network-online.target" ] ++ deps;
          wants = [ "network-online.target" ];
          requires = deps;
          serviceConfig = lib.mkMerge [
            {
              ExecStart = s.command;
              DynamicUser = true;
              Restart = "on-failure";
              RestartSec = "10s";
              NoNewPrivileges = true;
              PrivateTmp = true;
              ProtectSystem = "strict";
              ProtectHome = true;
            }
            (lib.mkIf s.token { LoadCredential = [ "token:${tokenDir}/${s.name}" ]; })
            s.serviceConfig
          ];
        }
      ) units
      // {
        mcp-tokens = {
          description = "Bearer tokens for the token-protected MCP servers";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            # No RemainAfterExit: it re-runs before each dependent starts, so a
            # new server gets its token without a manual restart.
            Type = "oneshot";
            StateDirectory = "mcp-tokens";
            StateDirectoryMode = "0700";
            UMask = "0077";
          };
          script = ''
            for name in ${toString (lib.naturalSort config.nic.mcpTokens)}; do
              f=${tokenDir}/$name
              [ -s "$f" ] || ${pkgs.openssl}/bin/openssl rand -hex 32 > "$f"
            done
          '';
        };
      };

    services.socketActivate = lib.mapAttrs (unit: s: {
      enable = true;
      realUnit = "${unit}.service";
      listen = [ "127.0.0.1:${toString s.proxyPort}" ];
      backend = "127.0.0.1:${toString s.internalPort}";
      idleSec = 600;
      readyProbe = {
        url = "http://127.0.0.1:${toString s.internalPort}/health";
      }
      // s.readyProbe;
    }) units;

    nic.services = lib.mapAttrs (_: s: {
      inherit (s) backup backupNote;
      public = {
        inherit (s) order authenticated;
        port = s.publicPort;
        backend = "http://127.0.0.1:${toString s.proxyPort}";
        funnel = false;
      };
    }) units;
  };
}
