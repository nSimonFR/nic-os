# No ollama/Immich ML on the GPU while a game runs, gamemoderun or not
# (2026-12-01: PEAK + an ollama load → Xid 62, wedged GPU). They refuse to start
# during a game, are stopped within 5 s of one starting, restarted 2 min after.
# A game is a Steam launch or VODKA (GTA VI through umu, outside Steam).
# The auto-upgrade waits too: a switch reloads Hyprland (monitor modes, VRAM) under
# the game (2026-12-13: GTA VI on a full card → NVKMS allocation failures). A skipped
# run is not a failure; the next 15-min tick retries.
{ pkgs, ... }:
let
  # `[ ]`: the pattern must not match its own command line. ollama and Immich ML start
  # together, so each check saw the other's pgrep, took it for a game and skipped the start.
  gaming = pkgs.writeShellScript "gaming" "${pkgs.procps}/bin/pgrep -f 'SteamLaunch[ ]AppId=|vodka(-continued)?\\.exe run ' >/dev/null";
  # `+`: outside the unit sandbox (ProtectProc hides other users' processes).
  noGame.serviceConfig.ExecCondition = "+${pkgs.writeShellScript "no-game" "! ${gaming}"}";
in
{
  systemd.services.ollama = noGame;
  systemd.services.immich-machine-learning = noGame;
  systemd.services.nixos-upgrade = noGame;

  systemd.services.game-gpu-guard = {
    wantedBy = [ "multi-user.target" ];
    script = ''
      while sleep 5; do
        if ${gaming}; then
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
