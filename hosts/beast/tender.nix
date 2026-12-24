# Tender: RomM's games in Steam on beast, played through RetroDECK. Same package and start
# script as the Deck (hosts/steamdeck/README.md, "Games from RomM"), for one Steam account.
{
  lib,
  pkgs,
  tailnetFqdn,
  ...
}:
let
  tender = pkgs.writeShellApplication {
    name = "nic-tender";
    runtimeInputs = with pkgs; [
      coreutils
      gawk
    ];
    text = ''
      ROMM_URL=https://${tailnetFqdn}:3720
      TENDER=${lib.getExe pkgs.romm-tender}
      ACCOUNT=wycer
      ${builtins.readFile ../steamdeck/tender.sh}
    '';
  };
in
{
  services.flatpak.packages = [
    {
      appId = "net.retrodeck.retrodeck"; # 0.10.10b, the Deck's version: they share saves
      origin = "flathub";
      commit = "edd2837718838f164bda1bde59ccb94e423f7fce4f349f5f7f585cf5b3b10c51"; # no-renovate: moves with hosts/steamdeck/flatpak.nix
    }
  ];

  # Steam's debugger on 127.0.0.1:8080, the only way Tender's panel gets into Steam. Read
  # when Steam starts.
  home.file.".local/share/Steam/.cef-enable-remote-debugging".text = "";

  systemd.user.services.nic-tender = {
    Unit.Description = "Tender: RomM library in Steam";
    Service = {
      ExecStart = lib.getExe tender;
      # It calls the system's flatpak.
      Environment = [ "PATH=/run/current-system/sw/bin" ];
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "default.target" ];
  };
}
