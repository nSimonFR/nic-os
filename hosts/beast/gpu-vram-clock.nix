# Cap the 3080 Ti FE's GDDR6X at 8501 MHz (stock 9501) with an NVML memory offset of
# -1000 MHz (-2000 in NVML's half-MHz units, the floor). At stock memory clock the card
# hangs on load steps (Xid 175 "GPU memory subsystem timeout", then 154 PF FLR) whatever
# the power. 2026-12-16 bisection at 350 W, fans auto: 8251/8501/8626 held, 8751 and
# stock hung. With fans forced to 30 % even 8251 hangs; only 5001 always holds.
# Fallback if hangs return: `nvidia-smi -lmc 5001,5001` (an offset is ignored while
# -lmc is set). Unlike -lmc, the offset also holds with two monitors on (card in P0).
# Remove after a repad or a card swap passes the same tests.
# Re-applied after resume: hibernate power-cycles the GPU and drops the offset.
{ config, pkgs, ... }:
let
  smi = "${config.hardware.nvidia.package.bin}/bin/nvidia-smi";
  memOffset = pkgs.writers.writePython3 "gpu-mem-offset" { flakeIgnore = [ "E501" ]; } ''
    import ctypes
    import sys

    n = ctypes.CDLL("${config.hardware.nvidia.package}/lib/libnvidia-ml.so.1")
    n.nvmlInit_v2()
    h = ctypes.c_void_p()
    n.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(h))
    rc = n.nvmlDeviceSetMemClkVfOffset(h, -2000)
    if rc:
        sys.exit(f"nvmlDeviceSetMemClkVfOffset failed rc={rc}")
  '';
in
{
  systemd.services.gpu-vram-clock = {
    description = "Cap the GPU memory clock below the hanging stock speed";
    wantedBy = [
      "multi-user.target"
      "post-resume.target"
    ];
    after = [ "post-resume.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = [
        "${smi} -pm 1"
        "${smi} -rmc"
        "${memOffset}"
      ];
    };
  };
}
