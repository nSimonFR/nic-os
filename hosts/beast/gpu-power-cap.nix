# TEMPORARY: cap the 3080 Ti FE until its 12-pin adapter gets a second PCIe cable.
# Both 8-pin inputs hang off ONE daisy-chained Corsair cable, the lead for the
# Xid 175 hangs on load steps (2026-12-14). A watt cap alone did not help (hung at
# 250 W on 2026-12-10); a clock cap trims the transients. Remove once rewired.
# Re-applied after resume: hibernate power-cycles the GPU and drops both settings.
{ config, ... }:
let
  smi = "${config.hardware.nvidia.package.bin}/bin/nvidia-smi";
in
{
  systemd.services.gpu-power-cap = {
    description = "Cap the GPU power and clocks until it is rewired";
    wantedBy = [
      "multi-user.target"
      "post-resume.target"
    ];
    after = [ "post-resume.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = [
        "${smi} -pm 1"
        "${smi} -pl 220"
        "${smi} -lgc 210,1500"
      ];
    };
  };
}
