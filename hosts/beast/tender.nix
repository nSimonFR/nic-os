# Tender on beast: the Deck's module, for one Steam account.
{ lib, pkgs, ... }:
let
  steamMenuFront = pkgs.writers.writePython3Bin "steam-menu-front" {
    flakeIgnore = [
      "E501"
      "W503"
    ];
    makeWrapperArgs = [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath [
        pkgs.hyprland
        pkgs.coreutils
      ])
    ];
  } (builtins.readFile ./steam-menu-front.py);
in
{
  imports = [
    ../steamdeck/tender.nix
    ../steamdeck/dolphin-pad-order.nix
  ];

  nic.tender.mirrorAccounts = false; # one account: games are added by hand

  systemd.user.services.nic-tender.Service.Environment = [ "ACCOUNT=wycer" ];

  # At login too: a controller that stays plugged in triggers no change.
  systemd.user.services.nic-dolphin-pad-order.Install.WantedBy = [ "default.target" ];
  systemd.user.services.nic-dolphin-deck-pad.Install.WantedBy = lib.mkForce [ ]; # no built-in controls here

  # Steam's menu is out of reach of a sandboxed game: the PS/Guide button raises Big Picture.
  systemd.user.services.steam-menu-front = {
    Unit = {
      Description = "Bring Steam's menu in front of RetroDECK games";
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
    };
    Service = {
      ExecStart = lib.getExe steamMenuFront;
      Restart = "always";
      RestartSec = 5;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };

  services.flatpak.packages = [
    {
      appId = "net.retrodeck.retrodeck"; # 0.10.10b, the Deck's version: they share saves
      origin = "flathub";
      commit = "edd2837718838f164bda1bde59ccb94e423f7fce4f349f5f7f585cf5b3b10c51"; # no-renovate: moves with hosts/steamdeck/flatpak.nix
    }
  ];

  # Vulkan lists the CPU's built-in GPU first, and emulators take the first one.
  services.flatpak.overrides."net.retrodeck.retrodeck".Environment.VK_LOADER_DRIVERS_SELECT =
    "*nvidia*";

  # Steam's debugger, read when Steam starts: the only way in for Tender's panel.
  home.file.".local/share/Steam/.cef-enable-remote-debugging".text = "";
}
