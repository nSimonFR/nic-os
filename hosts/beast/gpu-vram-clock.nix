# The 3080 Ti FE's memory path is failing: under load steps it hangs with Xid 175
# "GPU memory subsystem timeout (type 1)" (the driver's own check: a TLB invalidate
# never completes, the memory unit is stuck), then 154 PF FLR. No setting removes it
# short of memory 5001 MHz or core <= 1200 MHz; these three lower the rate instead.
# 2026-12-21..23 8 h soaks (Ollama + gpu_burn steps), per load resume:
#   stock 9251, fans auto ................ 5 hangs / 103
#   8501, fans auto ...................... 1 / 216 (hung after 11 min)
#   8501, fans 80 %, core <= 1700 MHz .... 1 / 1220 (hung after 4 h 35)
#   8751, same fans and core cap ......... 0 / 1993 (full 8 h)
#   9001, same fans and core cap ......... 1 / 49 (hung after 11 min)
# - Memory: NVML offset -750 MHz (-1500 in half-MHz units): 8501 under CUDA (P2, stock
#   9251), 8751 in games (P0, stock 9501). If it hangs again, go back to -2000 (the floor).
# - Core: locked to 210-1700 MHz (no cost under heavy load, where it ran 1600-1700).
# - Fans: 80 % while the GPU is busy, the driver's curve when idle (gpu-fan-floor).
# Re-applied after resume: hibernate power-cycles the GPU and drops all three.
# Safe fallback: `nvidia-smi -lmc 5001,5001` (ignored while two monitors keep it in P0).
{ config, pkgs, ... }:
let
  smi = "${config.hardware.nvidia.package.bin}/bin/nvidia-smi";
  nvml = "${config.hardware.nvidia.package}/lib/libnvidia-ml.so.1";
  memOffset = pkgs.writers.writePython3 "gpu-mem-offset" { flakeIgnore = [ "E501" ]; } ''
    import ctypes
    import sys

    n = ctypes.CDLL("${nvml}")
    n.nvmlInit_v2()
    h = ctypes.c_void_p()
    n.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(h))
    rc = n.nvmlDeviceSetMemClkVfOffset(h, -1500)
    if rc:
        sys.exit(f"nvmlDeviceSetMemClkVfOffset failed rc={rc}")
  '';
  # 80 % once utilisation stays >= 50 % for 2 s, back to auto after 30 s below it.
  fanFloor = pkgs.writers.writePython3 "gpu-fan-floor" { flakeIgnore = [ "E501" ]; } ''
    import ctypes
    import time

    FLOOR, BUSY, IDLE_S = 80, 50, 30


    class Util(ctypes.Structure):
        _fields_ = [("gpu", ctypes.c_uint), ("memory", ctypes.c_uint)]


    n = ctypes.CDLL("${nvml}")
    n.nvmlInit_v2()
    h = ctypes.c_void_p()
    n.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(h))
    fans = ctypes.c_uint()
    n.nvmlDeviceGetNumFans(h, ctypes.byref(fans))


    def setfans(pct):
        for i in range(fans.value):
            if pct is None:
                n.nvmlDeviceSetDefaultFanSpeed_v2(h, i)
            else:
                n.nvmlDeviceSetFanSpeed_v2(h, i, pct)


    forced, busy_n, idle_since = False, 0, 0.0
    try:
        while True:
            u = Util()
            if n.nvmlDeviceGetUtilizationRates(h, ctypes.byref(u)) != 0:
                raise SystemExit("NVML read failed")  # GPU gone (resume, reset): systemd restarts us
            now = time.monotonic()
            if u.gpu >= BUSY:
                busy_n += 1
                idle_since = now
                if not forced and busy_n >= 2:
                    setfans(FLOOR)
                    forced = True
            else:
                busy_n = 0
                if forced and now - idle_since >= IDLE_S:
                    setfans(None)
                    forced = False
            time.sleep(1)
    finally:
        if forced:
            setfans(None)
  '';
in
{
  systemd.services.gpu-vram-clock = {
    description = "Cap the GPU memory and core clocks below the hanging stock speeds";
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
        "${smi} -lgc 210,1700"
      ];
    };
  };

  systemd.services.gpu-fan-floor = {
    description = "Hold the GPU fans at 80 % while it is busy";
    wantedBy = [ "multi-user.target" ];
    after = [ "gpu-vram-clock.service" ];
    serviceConfig = {
      ExecStart = fanFloor;
      Restart = "always";
      RestartSec = 5;
    };
  };
}
