# Home Manager for the stock-SteamOS Deck (user deck). Standalone, not ./home:
# that pulls in agenix secrets the Deck can't decrypt and the agent tooling.
#   home-manager switch --flake github:nSimonFR/nic-os#deck@steamdeck
{ pkgs, ... }:
{
  imports = [
    ./auto-update.nix
    ./beszel-agent.nix
    ./decky-update.nix
    ./dolphin-pad-order.nix
    ./flatpak.nix
    ./moonlight.nix
    ./ge-proton-update.nix
    ./kdeconnect.nix
    ./per-user-saves.nix
    ./retroarch-buttons.nix
    ./tender.nix
    ./wifivault.nix
  ];

  home = {
    username = "deck";
    homeDirectory = "/home/deck";
    stateVersion = "26.05";
    packages = with pkgs; [
      btop
      fd
      git
      htop
      jq
      mosh
      ncdu
      ripgrep
      rsync
      tmux
      tree
    ];
  };
  home.file.".local/share/nic-os/findmy-advertise.py".source = ../../shared/findmy-advertise.py;
  programs.home-manager.enable = true;
}
