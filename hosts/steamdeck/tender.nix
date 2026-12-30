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

  config.systemd.user = {
    services.nic-tender = {
      Unit = {
        Description = "Tender: RomM library in Steam";
        Wants = [ "nic-romm-files.service" ];
      };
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

    # Not part of nic-tender: an account switch would cut a texture download short.
    services.nic-romm-files = {
      Unit.Description = "Cheats, HD textures and core options from RomM";
      Service = {
        Type = "oneshot";
        # Changes made while it runs are not seen: let a short download end first.
        ExecStartPre = "${pkgs.coreutils}/bin/sleep 20";
        ExecStart = "${lib.getExe pkgs.python3} ${./romm-files.py} %h/.config/romm-tender";
      };
    };
    # GameCube, Wii and PS2 saves, until Tender syncs them (its issue #901).
    services.nic-save-backup = {
      Unit.Description = "Saves Tender does not sync, to RomM";
      Service = {
        Type = "oneshot";
        ExecStart = "${lib.getExe pkgs.python3} ${./save-backup.py} %h/.config/romm-tender";
        # pgrep: SteamOS's, or NixOS's on beast.
        Environment = [ "PATH=/run/current-system/sw/bin:/usr/bin" ];
        Nice = 10;
      };
    };
    timers.nic-save-backup = {
      Unit.Description = "Saves Tender does not sync, to RomM, every 10 minutes";
      Timer = {
        OnStartupSec = "3min";
        OnUnitActiveSec = "10min";
      };
      Install.WantedBy = [ "timers.target" ];
    };
    # A game Tender has just downloaded gets its textures.
    paths.nic-romm-files = {
      Unit.Description = "GameCube and Wii games added here";
      Path.PathChanged = [
        "%h/retrodeck/roms/gc"
        "%h/retrodeck/roms/wii"
      ];
      Install.WantedBy = [ "default.target" ];
    };
  };
}
