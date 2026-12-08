# One always-on MCP front (nicos-scripts mcp-front, ~20 MB) for Aperture's sleepy
# connectors. It answers initialize and the list methods from each backend's last
# answers and wakes a backend only for a tool call. Aperture re-lists every
# connector about hourly: through the socket proxies that started 11-15 services,
# ~2 GB of memory peaks per wave, ~57 waves in 48 h (2026-12-08).
# The connectors are set by aperture-sync.nix; each upstream is the connector's
# own public URL, so the apps and their proxies are unchanged.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nic.mcpFront;
  port = 13372;
in
{
  options.nic.mcpFront.connectors = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          upstream = lib.mkOption { type = lib.types.str; };
          # A new value drops the cached listing: derive it from the server's unit.
          revision = lib.mkOption { type = lib.types.str; };
        };
      }
    );
    default = { };
    description = "Connector id → upstream MCP URL, served at <front>/<id>/mcp.";
  };

  config = lib.mkIf (cfg.connectors != { }) {
    systemd.services.mcp-front = {
      description = "Always-on MCP front for Aperture's sleepy connectors";
      after = [
        "network-online.target"
        "tailscaled.service"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        MCP_FRONT_PORT = toString port;
        MCP_FRONT_CONFIG = "${pkgs.writeText "mcp-front.json" (builtins.toJSON cfg.connectors)}";
      };
      serviceConfig = {
        ExecStart = "${pkgs.nicos-scripts}/bin/mcp-front";
        DynamicUser = true;
        StateDirectory = "mcp-front";
        Restart = "always";
        RestartSec = 5;
        MemoryMax = "96M";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
      };
    };

    nic.services.mcp-front = {
      backup = [ "none" ];
      backupNote = "a cache of MCP listings, rebuilt from the backends";
      public = {
        order = 186;
        port = 4130;
        backend = "http://127.0.0.1:${toString port}";
        funnel = false;
        # Each backend checks its own credentials; a cached listing is served only
        # to the credentials that recorded it.
        authenticated = true;
      };
    };
  };
}
