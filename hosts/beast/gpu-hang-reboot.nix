# Reboot on an unrecoverable NVIDIA Xid instead of waiting for the hung_task
# panic: 2026-12-06 the GPU died at 22:05 (Xid 154 "GPU Reset Required" at
# 22:06) and the panic only rebooted at 22:14. Every GPU client is wedged by
# then, so nothing is lost by rebooting at once.
{ pkgs, ... }:
let
  notify = (import ../../shared/notify.nix { inherit pkgs; }).agent {
    name = "gpu-hang";
    source = "gpu-hang-reboot";
  };
  # 62: GSP/PMU halt, 79: fallen off the bus, 154: only when it asks for a reset.
  fatal = "NVRM: Xid .*: (62|79), |NVRM: Xid .*: 154, .* to 0x[0-9a-f]+ \\((GPU Reset|Node Reboot) Required\\)";
in
{
  systemd.services.gpu-hang-reboot = {
    description = "Reboot beast on an unrecoverable NVIDIA Xid";
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.systemd
      pkgs.coreutils
    ];
    script = ''
      journalctl -k -f -n0 -o cat --grep=${pkgs.lib.escapeShellArg fatal} | while IFS= read -r line; do
        echo "fatal GPU fault: $line"
        ${notify} --immediate --project beast --message "GPU hung, rebooting beast now: $line" </dev/null
        timeout 10 sync || true
        echo b >/proc/sysrq-trigger
      done
    '';
    serviceConfig.Restart = "always";
  };
}
