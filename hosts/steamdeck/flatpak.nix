# Flatpaks of the deck user, declared. flake.nix points pkgs.flatpak at SteamOS's own
# /usr/bin/flatpak. Dropping an app from this list uninstalls it on the next activation;
# apps installed outside it are left alone (uninstallUnmanaged stays false). Steam
# shortcuts to these apps are not managed here.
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
      # Epic, GOG and Amazon libraries. Add its games to Steam from Heroic's game menu
      # ("Add to Steam") or SRM for Game Mode; games-to-ryot then counts their time.
      "com.heroicgameslauncher.hgl"
      # Media.
      "com.spotify.Client"
      "tv.plex.PlexHTPC"
      # Browser, opened from the Steam menu by decky-browser-menu/; Firefox is its fallback.
      "com.brave.Browser"
      "org.mozilla.firefox"
      # Voice chat.
      "dev.vencord.Vesktop"
      # Moonlight client for beast's Sunshine (hosts/beast/sunshine.nix): streams games
      # Steam Remote Play can't (vodka/umu).
      "com.moonlight_stream.Moonlight"
    ];
  };
}
