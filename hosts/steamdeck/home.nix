# Home Manager for the stock-SteamOS Deck (user deck). Standalone, not ./home:
# that pulls in agenix secrets the Deck can't decrypt and the agent tooling.
#   home-manager switch --flake github:nSimonFR/nic-os#deck@steamdeck
{ pkgs, ... }:
{
  imports = [
    ../../shared/kdeconnect-home.nix
    ./auto-update.nix
    ./beszel-agent.nix
    ./decky-update.nix
    ./flatpak.nix
    ./moonlight.nix
    ./ge-proton-update.nix
    ./per-user-saves.nix
    ./save-history.nix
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

  # Shared clipboard with the other machines (shared/kdeconnect-home.nix).
  nic.kdeconnect = {
    enable = true;
    host = "steamdeck";
    daemon = false; # SteamOS starts its own in Desktop Mode
  };

  # SteamOS runs KDE Connect in Desktop Mode only; this runs it in Game Mode too, so the Deck
  # stays reachable (files, battery, pings). The clipboard still won't sync there: gamescope
  # owns it.
  systemd.user.services.kdeconnect-gamemode = {
    Unit = {
      Description = "KDE Connect in Game Mode";
      PartOf = [ "gamescope-session.target" ];
      After = [ "gamescope-session.target" ];
    };
    Service = {
      # Bluetooth link provider off: peers are on the tailnet (customDevices), and its endless
      # BLE discovery shares the radio with Wi-Fi. Toggling it over D-Bus segfaults 26.04.
      ExecStartPre = toString (
        pkgs.writeShellScript "kdeconnect-no-bluetooth" ''
          c=$HOME/.config/kdeconnect/config
          [ -f "$c" ] || exit 0
          ${pkgs.gnused}/bin/sed -i '/^disabled_providers=/d; s/^\[General\]$/[General]\ndisabled_providers=AsyncLinkProvider/' "$c"
        ''
      );
      ExecStart = "/usr/bin/kdeconnectd";
      Environment = [
        "DISPLAY=:0"
        "QT_QPA_PLATFORM=xcb"
      ];
      Restart = "on-failure";
      RestartSec = 10;
    };
    Install.WantedBy = [ "gamescope-session.target" ];
  };
}
