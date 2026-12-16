# Lock the 3080 Ti FE's GDDR6X at 5001 MHz (stock 9501). At stock memory clock the
# card hangs on load steps (Xid 175 "GPU memory subsystem timeout", then 154 PF FLR)
# whatever the power: 350 W, 250 W, 220 W + 1500 MHz, one or two PCIe cables.
# 2026-12-16 at 350 W with free GPU clocks: 5001 MHz held 60 min of Ollama bursts and
# gpu_burn + CPU steps, 9251 MHz hung after 11 min. Suspect: the VRAM or its cooling
# (FE memory pads). Remove after a repad or a card swap passes the same tests.
# Re-applied after resume: hibernate power-cycles the GPU and drops the lock.
{ config, ... }:
let
  smi = "${config.hardware.nvidia.package.bin}/bin/nvidia-smi";
in
{
  systemd.services.gpu-vram-clock = {
    description = "Lock the GPU memory clock below the hanging stock speed";
    wantedBy = [
      "multi-user.target"
      "post-resume.target"
    ];
    after = [ "post-resume.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = [
        "${smi} -pm 1"
        "${smi} -lmc 5001,5001"
      ];
    };
  };
}
