# hosts/rpi5/knowledge/open-knowledge.nix
#
# OpenKnowledge serving the markdown notes in the Nextcloud folder (/mnt/data/cloud/NOTES):
# web editor, live collaboration and an MCP endpoint at /mcp. Replaces AFFiNE.
#
# ⚠ NO AUTHENTICATION: anyone who reaches the port can read and edit every note, and the
#   MCP is unauthenticated too. Tailnet-only (never funnel); shared users are limited to
#   this port by shared/tailscale-acl.json5.
#
# Runs as nsimon because Claude and Hermes edit the same files directly. HOME is the state dir: `open-knowledge start` installs skill bundles into
# $HOME, which must not be ~/.claude.
#
# The editor's agent panel runs Claude through ACP (`npx -y @agentclientprotocol/claude-agent-acp`,
# inheriting this unit's env): it talks to Aperture like Cyrus, the gate injects the OAuth
# token, and CLAUDE_CODE_EXECUTABLE swaps the SDK's downloaded binary for the Nix one.
{
  config,
  pkgs,
  lib,
  unstablePkgs,
  apertureUrl,
  ...
}:
let
  pkg = pkgs.callPackage ../../../pkgs/services/open-knowledge { };
  # The socket (what Caddy reaches) and the app behind it, which sleeps when idle.
  internalPort = 13354;
  backendPort = 13355;
  notesDir = "/mnt/data/cloud/NOTES";
  occ = "${config.services.nextcloud.occ}/bin/nextcloud-occ";
  stateDir = "/var/lib/open-knowledge";
  claudeCode = pkgs.callPackage ../../../pkgs/agents/claude-code.nix {
    inherit (unstablePkgs) claude-code;
  };
  # Its Claude Code sessions run on the personal Pro token, through Aperture.
  okStart = pkgs.writeShellScript "open-knowledge-start" ''
    CLAUDE_CODE_OAUTH_TOKEN="$(cat "$CREDENTIALS_DIRECTORY/claude-token")"
    export CLAUDE_CODE_OAUTH_TOKEN
    exec ${lib.getExe pkg} "$@"
  '';

  # Telemetry: no remote export without OTEL_* vars; this also stops the local span log,
  # which otherwise grows inside the notes folder (.ok/local/telemetry, ~34 MB in a week).
  globalConfig = pkgs.writeText "open-knowledge-global.yml" ''
    telemetry:
      localSink:
        enabled: false
      skillInstallReports:
        enabled: false
  '';
in
{
  # The source of the registry bind (BindPaths below): it must exist before the unit starts.
  systemd.tmpfiles.rules = [ "d ${stateDir}/.ok/local 0700 nsimon users -" ];

  systemd.services.open-knowledge = {
    description = "OpenKnowledge — markdown notes editor + MCP";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    # /mnt/data/cloud is a bind mount of the Nextcloud files dir (nextcloud.nix).
    unitConfig.RequiresMountsFor = [ notesDir ];
    # npx launches the ACP agent; rg replaces claude's vendored one (4K-page jemalloc aborts here).
    path = [
      pkgs.nodejs_24
      pkgs.ripgrep
      pkgs.git
    ];

    environment = {
      HOME = stateDir;
      XDG_CONFIG_HOME = "${stateDir}/.config";
      XDG_CACHE_HOME = "${stateDir}/.cache";
      XDG_DATA_HOME = "${stateDir}/.local/share";
      XDG_STATE_HOME = "${stateDir}/.local/state";
      DO_NOT_TRACK = "1";
      DISABLE_TELEMETRY = "1";
      # Required to serve on the tailnet URL; reachability is gated by Tailscale instead.
      OK_ALLOW_EXTERNAL = "1";
      SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
      CLAUDE_CODE_EXECUTABLE = lib.getExe claudeCode;
      USE_BUILTIN_RIPGREP = "0";
      ANTHROPIC_BASE_URL = apertureUrl;
      CLAUDE_CODE_ENABLE_TELEMETRY = "0";
    };

    serviceConfig = {
      Type = "simple";
      User = "nsimon";
      Group = "users";
      StateDirectory = "open-knowledge";
      WorkingDirectory = notesDir;
      ExecStartPre = "${pkgs.coreutils}/bin/install -D -m 0644 ${globalConfig} ${stateDir}/.ok/global.yml";
      LoadCredential = "claude-token:${config.age.secrets.claude-token-perso.path}";
      ExecStart = lib.concatStringsSep " " [
        "${okStart}"
        "start"
        "--bind 127.0.0.1"
        "-p ${toString backendPort}"
        "--no-open-browser"
        # Sleep is the socket proxy's job (socketActivate below), not the app's.
        "--idle-shutdown off"
        "--external-url ${config.nic.services.open-knowledge.public.publicUrl}"
      ];
      # earlyoom's SIGTERM ends it with exit 0, which on-failure would not restart.
      Restart = "always";
      RestartSec = "10";

      ProtectSystem = "strict";
      # Since 0.89 the content ownership registry sits in the passwd home
      # (os.userInfo().homedir, not $HOME): /home/nsimon/.ok/local/server-authority.sqlite.
      # No setting moves it, and with /home hidden the server exits on EACCES at start.
      # So /home is an empty tmpfs here and only that folder is bound in, from the state dir.
      ProtectHome = "tmpfs";
      BindPaths = [ "${stateDir}/.ok/local:/home/nsimon/.ok/local" ];
      ReadWritePaths = [ notesDir ];
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
    };
  };

  # Asleep unless the editor or its MCP is in use: awake all day it held ~150-370 MiB and
  # was psi-oom's most frequent victim (17 kills in 31 h on 2026-12-19/20), each kill a
  # cold restart 10 s later. Aperture reaches the MCP through aperture-codemode-direct
  # (`notes` in aperture-sync.nix), so its hourly re-list does not wake it.
  services.socketActivate.open-knowledge = {
    enable = true;
    realUnit = "open-knowledge.service";
    listen = [ "127.0.0.1:${toString internalPort}" ];
    backend = "127.0.0.1:${toString backendPort}";
    readyProbe = {
      url = "http://127.0.0.1:${toString backendPort}/health";
      timeoutSec = 120;
    };
  };

  # Files written here (editor, agents) stay invisible to Nextcloud's apps until scanned;
  # the folder is small (~1k files, ~3 s).
  systemd.services.open-knowledge-nc-scan = {
    description = "Index the notes folder into Nextcloud";
    after = [ "phpfpm-nextcloud.service" ];
    unitConfig.ConditionMemoryPressure = "10%/1min";
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      ExecStart = "${occ} files:scan --path /nsimon/files/NOTES --quiet";
    };
  };
  systemd.timers.open-knowledge-nc-scan = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      # Each run boots PHP (~100 MiB).
      OnUnitActiveSec = "30min";
    };
  };

  nic.services.open-knowledge = {
    backup = [ "mnt-data" ];
    appUnits = [ "open-knowledge.service" ];

    public = {
      order = 70;
      port = 3980;
      backend = "http://127.0.0.1:${toString internalPort}";
      tile = {
        name = "Notes";
        icon = "mdi-notebook-outline";
        group = "Docs & media";
        description = "Markdown notes & wiki (OpenKnowledge)";
        widget = {
          type = "customapi";
          url = "http://127.0.0.1:8087/openknowledge";
          refreshInterval = 3600000;
          mappings = [
            {
              field = "docs";
              label = "Docs";
              format = "number";
            }
            {
              field = "edited_7d";
              label = "Edited 7d";
              format = "number";
            }
            {
              field = "storage";
              label = "Storage";
              format = "bytes";
            }
          ];
        };
      };
    };
  };
}
