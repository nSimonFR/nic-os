# No ollama/Immich ML on the GPU while a Steam game runs, gamemoderun or not
# (2026-12-01: PEAK + an ollama load → Xid 62, wedged GPU). Restarted 2 min after.
{ pkgs, ... }:
{
  systemd.services.game-gpu-guard = {
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.procps ];
    script = ''
      while sleep 5; do
        if pgrep -f 'SteamLaunch AppId=' >/dev/null; then
          systemctl stop ollama immich-machine-learning
          last=$SECONDS
        elif [ -n "$last" ] && ((SECONDS - last >= 120)); then
          systemctl start ollama immich-machine-learning
          last=
        fi
      done
    '';
    serviceConfig.Restart = "always";
  };
}
