# Only one RetroArch at a time. The EmuDeck launcher shows nothing for ~11 s (git pull,
# launcher copies) before RetroArch opens, so a second press on Play starts a second
# RetroArch on the same game. Both write the in-game save on exit and the one that
# closes last wins: on 2026-12-08 an idle duplicate wrote the old save over a 1 h session.
# The newest duplicate is SIGKILLed within a second of starting (it has written nothing
# yet; SIGKILL skips the save-on-exit), so the first one stays on screen.
# README: "One RetroArch at a time".
{ lib, pkgs, ... }:
let
  guard = pkgs.writeShellApplication {
    name = "nic-retroarch-single-instance";
    runtimeInputs = with pkgs; [
      coreutils
      procps
    ];
    text = ''
      # Only kill a duplicate this young: an older one may be the copy someone is playing.
      max_age=30
      while sleep 1; do
        # Oldest first; keep the first, kill young newer ones.
        mapfile -t procs < <(ps -C retroarch -o pid=,etimes= --sort=start_time)
        ((''${#procs[@]} > 1)) || continue
        read -r first _ <<<"''${procs[0]}"
        for line in "''${procs[@]:1}"; do
          read -r pid age <<<"$line"
          if ((age <= max_age)); then
            echo "second RetroArch (pid $pid, ''${age}s old) killed; keeping pid $first"
            kill -KILL "$pid" || true
          fi
        done
      done
    '';
  };
in
{
  home.packages = [ guard ];

  systemd.user.services.nic-retroarch-single-instance = {
    Unit.Description = "Kill a second RetroArch before it can overwrite the first one's save";
    Service = {
      ExecStart = lib.getExe guard;
      Restart = "always";
      RestartSec = 2;
    };
    Install.WantedBy = [ "default.target" ];
  };
}
