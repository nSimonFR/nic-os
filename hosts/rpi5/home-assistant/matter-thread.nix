# Matter over Thread for Home Assistant.
#
# Radio: SMLIGHT SLZB-07Mg24 (EFR32MG24, CP2102N) on a USB 2 port, flashed by
# hand on 2026-12-08 with Nerivec's OpenThread RCP 2.7.2.0, 921600 baud, hardware
# flow control (smlight_slzb07Mg24_openthread_rcp_2.7.2.0_GitHub-fb0446f53_921600_hw_flow.gbl,
# release v2025.6.2-update1). Reflash/probe as root with
# `universal-silabs-flasher --device <dev> flash --profile slzb07 --firmware <gbl>`.
#
# - otbr-agent: Thread border router, REST API on 127.0.0.1:8081 (HA's `otbr`
#   integration). Its built-in mDNS publisher advertises the network on end0.
# - matterjs-server: Matter controller, WebSocket on 127.0.0.1:5580 (HA's
#   `matter` integration). python-matter-server was archived upstream on
#   2026-06-23; matterjs-server is its drop-in successor and what HA's add-on runs.
#
# HA config entries (added once, UI or API): Open Thread Border Router →
# http://127.0.0.1:8081, Matter → ws://127.0.0.1:5580/ws.
{ pkgs, ... }:
let
  radio = "/dev/serial/by-id/usb-SMLIGHT_SMLIGHT_SLZB-07Mg24_da79354a5fe7ed11b7e8cc770b2af5ab-if00-port0";
  backupDir = "/mnt/data/backups/matter-thread";
in
{
  services.openthread-border-router = {
    enable = true;
    # rpi5's wired NIC; the module's default (eth0) does not exist here. The
    # module also sets accept_ra = 2 on it, so forwarding keeps the LAN IPv6.
    backboneInterfaces = [ "end0" ];
    radio = {
      device = radio;
      baudRate = 921600;
      flowControl = true;
    };
    rest.listenAddress = "127.0.0.1";
  };

  services.matterjs-server = {
    enable = true;
    # Without it matter.js may pick tailscale0 for mDNS/operational traffic.
    extraArgs = [ "--primary-interface=end0" ];
  };

  # mDNS (5353) lets the controller find devices and answers queries for the
  # Thread network; Matter operational traffic (5540) comes from LAN/Wi-Fi
  # devices and, routed through wpan0, from Thread devices. Both listed in
  # security/security-policy.nix lanUdp.
  networking.firewall.allowedUDPPorts = [
    5353
    5540
  ];

  # psi-oom and earlyoom spare adj < 0: killing otbr-agent drops the whole mesh,
  # killing the controller drops every Matter device until it resubscribes.
  systemd.services.otbr-agent.serviceConfig.OOMScoreAdjust = -500;
  systemd.services.matterjs-server.serviceConfig.OOMScoreAdjust = -500;

  # Losing either directory means factory-resetting and re-pairing every device:
  # /var/lib/thread holds the Thread dataset (network key, channel, PAN ID),
  # /var/lib/private/matterjs-server the fabric root keys and paired nodes.
  systemd.tmpfiles.rules = [ "d ${backupDir} 0700 root root -" ];
  systemd.services.matter-thread-backup = {
    description = "Thread dataset + Matter fabric backup";
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      STAMP=$(${pkgs.coreutils}/bin/date +%F)
      rc=0
      ${pkgs.gnutar}/bin/tar -cf "${backupDir}/matter-thread-$STAMP.tar" -C /var/lib \
        thread private/matterjs-server || rc=$?
      # 1 = a file changed while read; 2+ is fatal.
      [ "$rc" -le 1 ]
      ${pkgs.findutils}/bin/find ${backupDir} -name 'matter-thread-*' -mtime +7 -delete
    '';
  };
  systemd.timers.matter-thread-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:00:00";
      Persistent = true;
    };
  };

  services.home-assistant.extraComponents = [
    "matter"
    "otbr"
    "thread"
  ];

  nic.services.matter-thread = {
    backup = [ "unit" ];
    backupUnits = [ "matter-thread-backup.service" ];
    appUnits = [
      "otbr-agent.service"
      "matterjs-server.service"
    ];
  };
}
