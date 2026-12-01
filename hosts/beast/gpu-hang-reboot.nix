# hosts/beast/gpu-hang-reboot.nix
#
# Reboot beast when the NVIDIA GPU stays hung. The RTX 3080 Ti stalls under load
# (`nvidia-modeset: ERROR: GPU:0: Error while waiting for GPU progress`, every 5 s)
# while PID 1 keeps running, so the SP5100 watchdog (systemd.watchdog) never fires.
# Same shape as the rpi5's psi-oom: one long-running service on a kernel signal.
# 2026-11-30 23:59: hung until someone pressed power at 00:07.
{ pkgs, ... }:
let
  hangMinutes = 10;
  gpuHangReboot = pkgs.writeShellApplication {
    name = "gpu-hang-reboot";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.systemd
    ];
    text = ''
      last=/var/lib/gpu-hang-reboot/last
      started=0

      reboot_now() {
        now=$(date +%s)
        # One reboot per hour: a hang that survives a reboot needs a power-cycle.
        if [ -e "$last" ] && [ $((now - $(cat "$last"))) -lt 3600 ]; then
          echo "GPU hung for $((now - started)) s but rebooted less than 1 h ago, leaving it"
          started=$now
          return
        fi
        echo "$now" >"$last"
        echo "GPU hung for $((now - started)) s, rebooting"
        sync
        systemctl reboot --no-block
        # A stalled stop job (the hung driver) never reaches the reboot: force it.
        sleep 60
        echo s >/proc/sysrq-trigger
        sleep 3
        echo b >/proc/sysrq-trigger
      }

      # Stall lines arrive every 5 s; 90 s without one means the GPU recovered.
      journalctl -k -b -n 0 -f -o cat |
        while true; do
          if IFS= read -r -t 90 line; then
            case $line in
            *'nvidia-modeset: ERROR: GPU:0: Error while waiting for GPU progress'*)
              now=$(date +%s)
              [ "$started" -ne 0 ] || started=$now
              [ $((now - started)) -lt $((${toString hangMinutes} * 60)) ] || reboot_now
              ;;
            esac
          elif [ $? -gt 128 ]; then
            started=0 # timeout: no stall line for 90 s
          else
            exit 1 # journalctl ended
          fi
        done
    '';
  };
in
{
  systemd.services.gpu-hang-reboot = {
    description = "Reboot when the NVIDIA GPU stays hung";
    wantedBy = [ "multi-user.target" ];
    # Must outlive shutdown.target so the sysrq fallback can still fire.
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      ExecStart = "${gpuHangReboot}/bin/gpu-hang-reboot";
      Restart = "always";
      RestartSec = 5;
      StateDirectory = "gpu-hang-reboot";
    };
  };
}
