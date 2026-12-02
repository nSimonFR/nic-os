# hosts/rpi5/security/sudo-ssh-agent.nix
#
# sudo on a Bitwarden SSH-agent signature, for when the user is at the Mac:
# the Mac reverse-forwards its Bitwarden agent to a per-connection
# `sudo-agent.<epoch>.sock` (hosts/nbookpro/sudo-agent-forward.nix) and
# `mac-sudo cmd` points pam_rssh at the newest one. Plain `sudo` never asks
# the Mac, so the password path (sudo-password.nix) can't stall on a prompt
# nobody is there to answer; a refused or missing signature falls through to
# the password.
#
# The tunnel comes in over Tailscale SSH, so tailscaled (root) owns the socket:
# only root, i.e. pam_rssh, can reach the agent. Bitwarden must still ask on
# every use (Settings → SSH agent → "Always"), or `mac-sudo` is silent root.
#
# A tunnel can stay up while its forwarded socket hangs (2026-11-22); a timer
# asks the newest socket for its keys and has the Mac restart the job when that
# stalls. Listing keys never prompts in Bitwarden; a signature would.
{ lib, pkgs, ... }:
let
  # The sudo key: its own Bitwarden SSH key item, never a login key.
  sudoKeys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBneog7+eqJyvLrDJoqjdtvlCz7dn4qp7VsXo7P1HeK1 rpi5 sudo"
  ];

  sshHome = "/home/nsimon/.ssh";
  mac = "macbook-pro-appleosx-15";

  tunnelCheck = pkgs.writeShellApplication {
    name = "mac-sudo-tunnel-check";
    runtimeInputs = with pkgs; [
      coreutils
      openssh
      util-linux
    ];
    text = ''
      shopt -s nullglob
      socks=(${sshHome}/sudo-agent*.sock)
      if [ "''${#socks[@]}" -gt 0 ]; then
        rc=0
        SSH_AUTH_SOCK=''${socks[-1]} timeout 15 ssh-add -L >/dev/null 2>&1 || rc=$?
        # 0: keys listed. 1: vault locked, no keys: the tunnel works. Else it is dead or hung.
        if [ "$rc" -le 1 ]; then exit 0; fi
        echo "agent socket ''${socks[-1]} failed (rc=$rc)"
      else
        echo "no agent socket"
      fi
      # As nsimon: the Mac admits tailnet identities, not root. $(id -u) is the Mac's.
      # shellcheck disable=SC2016
      runuser -u nsimon -- ssh -o BatchMode=yes -o ConnectTimeout=10 ${mac} \
        'launchctl kickstart -k gui/$(id -u)/org.nix-community.home.rpi5-sudo-agent' \
        && echo "restarted the Mac's tunnel" \
        || echo "could not reach the Mac"
    '';
  };
in
lib.mkIf (sudoKeys != [ ]) {
  security.pam.rssh = {
    enable = true;
    # Root-owned: a user-writable key file would let nsimon enrol its own key.
    settings.auth_key_file = "/etc/ssh/sudo_keys/$ruser";
  };
  security.pam.services.sudo.rssh = true;
  environment.etc."ssh/sudo_keys/nsimon".text = lib.concatLines sudoKeys;

  # Not failing when the Mac is asleep: that would fill --failed every night.
  systemd.services.mac-sudo-tunnel-check = {
    description = "Restart the Mac's sudo-agent tunnel when its socket hangs";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${tunnelCheck}/bin/mac-sudo-tunnel-check";
    };
  };
  systemd.timers.mac-sudo-tunnel-check = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "5min";
    };
  };

  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "mac-sudo";
      # Glob order = epoch order; the Mac deletes older sockets on reconnect.
      text = ''
        socks=(/home/nsimon/.ssh/sudo-agent*.sock)
        SSH_AUTH_SOCK=''${socks[-1]} exec /run/wrappers/bin/sudo "$@"
      '';
    })
  ];
}
