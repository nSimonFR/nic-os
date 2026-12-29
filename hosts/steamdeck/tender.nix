# Tender: the RomM library in Steam, one profile per Steam account. README: "Games from RomM".
# nic-per-user-saves stops it before the active account changes and starts it after.
{
  config,
  lib,
  pkgs,
  tailnetFqdn,
  ...
}:
let
  cfg = config.nic.tender;
  tender = pkgs.writeShellApplication {
    name = "nic-tender";
    runtimeInputs = with pkgs; [
      coreutils
      gawk
      jq
    ];
    text = ''
      ROMM_URL=https://${tailnetFqdn}:3720
      TENDER=${lib.getExe (pkgs.romm-tender.override { syncOnStart = cfg.mirrorAccounts; })}
      MIRROR=${lib.boolToString cfg.mirrorAccounts}
      CHEATS="${lib.getExe pkgs.python3} ${./romm-cheats.py}"
      ${builtins.readFile ./tender.sh}
    '';
  };
in
{
  options.nic.tender.mirrorAccounts = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Give every Steam account the same games, without pressing Sync.";
  };

  config.systemd.user.services.nic-tender = {
    Unit.Description = "Tender: RomM library in Steam";
    Service = {
      ExecStart = lib.getExe tender;
      # It calls the system's flatpak: SteamOS's, or NixOS's on beast.
      Environment = [ "PATH=/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin" ];
      Restart = "on-failure";
      RestartSec = 5;
      # A RomM that does not answer kept it here for 60 s, and the other player's Tender waiting.
      TimeoutStopSec = 5;
    };
    Install.WantedBy = [ "default.target" ];
  };
}
