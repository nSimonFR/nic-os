# hosts/beast/gpu-hang-reboot.nix
#
# Reboot beast when the NVIDIA GPU stays hung. The RTX 3080 Ti stalls under load
# (`nvidia-modeset: ERROR: GPU:0: Error while waiting for GPU progress`, every 5 s)
# while PID 1 keeps running, so the SP5100 watchdog (systemd.watchdog) never fires.
# A hang that clears by itself resets the clock; one that outlasts `hangMinutes` is
# treated as dead. 2026-11-30 23:59: hung until someone pressed power at 00:07.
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
      since=/run/gpu-hang-since
      last=/var/lib/gpu-hang-reboot/last
      now=$(date +%s)

      # Errors arrive every 5 s, so none in 90 s means the GPU recovered.
      n=$(journalctl -k -b --since '-90s' --no-pager 2>/dev/null |
        grep -c 'nvidia-modeset: ERROR: GPU:0: Error while waiting for GPU progress' || true)
      if [ "$n" -eq 0 ]; then
        rm -f "$since"
        exit 0
      fi

      [ -e "$since" ] || echo "$now" >"$since"
      started=$(cat "$since")
      [ $((now - started)) -ge $((${toString hangMinutes} * 60)) ] || exit 0

      # One reboot per hour: a hang that survives a reboot needs a power-cycle,
      # and looping would hide that.
      if [ -e "$last" ] && [ $((now - $(cat "$last"))) -lt 3600 ]; then
        echo "GPU hung since $started but rebooted less than 1 h ago, leaving it"
        exit 0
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
    '';
  };
in
{
  systemd.services.gpu-hang-reboot = {
    description = "Reboot when the NVIDIA GPU stays hung";
    # Must outlive shutdown.target so the sysrq fallback can still fire.
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${gpuHangReboot}/bin/gpu-hang-reboot";
      StateDirectory = "gpu-hang-reboot";
    };
  };
  systemd.timers.gpu-hang-reboot = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitActiveSec = "1min";
    };
  };
}
