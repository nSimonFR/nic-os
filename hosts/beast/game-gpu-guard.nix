# Keeps ollama and Immich ML off the GPU while any game runs: a Steam game
# (its `reaper SteamLaunch AppId=` process, whether or not it uses gamemoderun)
# or a gamemode client (flag written by the gamemode hooks in configuration.nix).
# Restarts them once no game has run for 2 min.
# 2026-12-01: PEAK without gamemoderun + an ollama model load → Xid 62, GPU wedged.
{ pkgs, ... }:
let
  services = "ollama immich-machine-learning";
in
{
  systemd.services.game-gpu-guard = {
    description = "Stop GPU services while a game runs";
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.procps
      pkgs.systemd
    ];
    script = ''
      stopped=0
      idle=0
      game_running() {
        pgrep -f 'SteamLaunch AppId=' >/dev/null && return 0
        compgen -G '/run/user/*/gamemode-active' >/dev/null
      }
      while :; do
        if game_running; then
          idle=0
          stopped=1
          for s in ${services}; do
            if systemctl is-active -q "$s"; then
              echo "game running: stopping $s"
              systemctl stop "$s" || true
            fi
          done
        elif [ "$stopped" = 1 ]; then
          idle=$((idle + 5))
          if [ "$idle" -ge 120 ]; then
            echo "no game for 2 min: starting ${services}"
            systemctl start ${services} || true
            stopped=0
            idle=0
          fi
        fi
        sleep 5
      done
    '';
    serviceConfig.Restart = "always";
  };
}
