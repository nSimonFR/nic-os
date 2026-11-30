# Flatpaks of the deck user, declared. flake.nix points pkgs.flatpak at SteamOS's own
# /usr/bin/flatpak. Nothing is uninstalled when it leaves this list (uninstallUnmanaged
# stays false), and Steam shortcuts to these apps are not managed here.
{ inputs, ... }:
{
  imports = [ inputs.nix-flatpak.homeManagerModules.nix-flatpak ];

  services.flatpak = {
    enable = true;
    update.auto = {
      enable = true;
      onCalendar = "weekly";
    };
    packages = [
      # Emulators EmuDeck installed.
      "io.github.shiiion.primehack"
      "net.kuribo64.melonDS"
      "org.DolphinEmu.dolphin-emu"
      "org.libretro.RetroArch"
      "org.ppsspp.PPSSPP"
      # Media.
      "com.spotify.Client"
      "tv.plex.PlexHTPC"
    ];
  };
}
