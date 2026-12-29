# `app-logs <unit> [--since=…] [--grep=…] [--lines=N]`: nsimon reads the journal of these
# units without root. The rest of the journal stays root-only: it carries secrets, so
# never list an auth, mail, messaging, finance, document or location unit here. The reader
# masks what looks like a credential, as a second layer: apps log URLs with tokens in them.
#
# Not a journald namespace (as tiny-llm-gate has): that gives the unit private mounts, and
# cachix-agent mounts the host's /run/agenix.d when it activates a system.
{ lib, pkgs, ... }:
let
  socket = "/run/app-logs.sock";
  units = [
    "aperture-config-sync"
    "backup-freshness"
    "cachix-agent"
    "home-assistant"
    "immich-server"
    "psi-oom"
    "restic-backups-storj-daily"
    "romm"
    "ryot"
    "t3code"
  ];
  reader = pkgs.writeShellApplication {
    name = "app-logs-reader";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.systemd
    ];
    text = builtins.readFile ../scripts/app-logs-reader.sh;
  };
in
{
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "app-logs";
      runtimeInputs = [ pkgs.socat ];
      # -t: keep reading after our half of the socket closes.
      text = ''
        printf '%s\n' "''${@:---help}" | socat -t 130 - UNIX-CONNECT:${socket}
      '';
    })
  ];

  systemd.sockets.app-logs = {
    description = "Journal of a few app units, for nsimon";
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = socket;
      Accept = true;
      MaxConnections = 4;
      SocketUser = "nsimon";
      SocketMode = "0600";
    };
  };

  systemd.services."app-logs@" = {
    description = "Journal of one app unit";
    environment.APP_LOGS_UNITS = lib.concatStringsSep " " units;
    unitConfig.CollectMode = "inactive-or-failed";
    serviceConfig = {
      ExecStart = lib.getExe reader;
      StandardInput = "socket";
      StandardOutput = "socket";
      StandardError = "socket";
      DynamicUser = true;
      SupplementaryGroups = [ "systemd-journal" ];
      RuntimeMaxSec = 120;
      MemoryMax = "128M";
      Nice = 10;
      CapabilityBoundingSet = "";
      PrivateNetwork = true;
      ProtectHome = true;
    };
  };
}
