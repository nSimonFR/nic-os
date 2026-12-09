# One RetroArch at a time: the launcher shows nothing for ~11 s, so a second press on Play
# starts a second RetroArch, and whichever closes last writes its save over the other's.
# A copy started within 30 s of the oldest is SIGKILLed (no save on exit). README: "One
# RetroArch at a time".
{ lib, pkgs, ... }:
let
  guard = pkgs.writeShellApplication {
    name = "nic-retroarch-single-instance";
    runtimeInputs = with pkgs; [
      coreutils
      procps
    ];
    text = ''
      # Copies started further apart are not a double press (e.g. an old one stuck on
      # exit): leave them alone.
      window=30
      while sleep 1; do
        mapfile -t procs < <(ps -C retroarch -o pid=,etimes= --sort=start_time)
        ((''${#procs[@]} > 1)) || continue
        read -r first first_age <<<"''${procs[0]}"
        for line in "''${procs[@]:1}"; do
          read -r pid age <<<"$line"
          if ((first_age - age <= window)); then
            echo "duplicate RetroArch (pid $pid, started ''$((first_age - age))s after pid $first) killed"
            kill -KILL "$pid" || true
          fi
        done
      done
    '';
  };
in
{
  home.packages = [ guard ];

  # Game Mode only (games are launched from there), like kdeconnect-gamemode.
  systemd.user.services.nic-retroarch-single-instance = {
    Unit = {
      Description = "Kill a second RetroArch before it can overwrite the first one's save";
      PartOf = [ "gamescope-session.target" ];
      After = [ "gamescope-session.target" ];
    };
    Service = {
      ExecStart = lib.getExe guard;
      Restart = "always";
      RestartSec = 2;
    };
    Install.WantedBy = [ "gamescope-session.target" ];
  };
}
