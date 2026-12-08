# Matter over Thread for HA. Radio: SMLIGHT SLZB-07Mg24, flashed 2026-12-08 with Nerivec's
# OpenThread RCP 2.7.2.0 (921600, hw flow): `universal-silabs-flasher --device <dev> flash
# --profile slzb07 --firmware <gbl>`. HA entries (UI, once): OTBR http://127.0.0.1:8081,
# Matter ws://127.0.0.1:5580/ws. matterjs-server, since python-matter-server was archived 2026-06.
{ pkgs, ... }:
let
  out = "/mnt/data/backups/matter-thread";
in
{
  services.openthread-border-router = {
    enable = true;
    backboneInterfaces = [ "end0" ]; # module default eth0 does not exist here
    radio = {
      device = "/dev/serial/by-id/usb-SMLIGHT_SMLIGHT_SLZB-07Mg24_da79354a5fe7ed11b7e8cc770b2af5ab-if00-port0";
      baudRate = 921600;
      flowControl = true;
    };
  };
  services.matterjs-server = {
    enable = true;
    extraArgs = [ "--primary-interface=end0" ]; # not tailscale0
  };
  services.home-assistant.extraComponents = [
    "matter"
    "otbr"
    "thread"
  ];

  # mDNS + Matter, listed in security/security-policy.nix lanUdp.
  networking.firewall.allowedUDPPorts = [
    5353
    5540
  ];
  # Spared by psi-oom/earlyoom: a kill drops the mesh or every Matter device.
  systemd.services.otbr-agent.serviceConfig.OOMScoreAdjust = -500;
  systemd.services.matterjs-server.serviceConfig.OOMScoreAdjust = -500;

  # Thread dataset + Matter fabric keys: losing them means re-pairing every device.
  systemd.services.matter-thread-backup = {
    startAt = "03:00";
    serviceConfig.Type = "oneshot";
    script = ''
      mkdir -p -m 700 ${out}
      ${pkgs.gnutar}/bin/tar -cf ${out}/$(date +%F).tar -C /var/lib thread private/matterjs-server || [ $? -eq 1 ]
      find ${out} -name '*.tar' -mtime +7 -delete
    '';
  };
  nic.services.matter-thread = {
    backup = [ "unit" ];
    backupUnits = [ "matter-thread-backup.service" ];
  };
}
