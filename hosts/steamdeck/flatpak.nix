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
      # Every emulator in one app (README: "Emulation"). Pinned: the first game start after a
      # RetroDECK update asks about backups and shows a changelog, so it is updated on
      # purpose. New commit: flatpak remote-info --log flathub net.retrodeck.retrodeck
      {
        appId = "net.retrodeck.retrodeck"; # 0.10.10b
        commit = "edd2837718838f164bda1bde59ccb94e423f7fce4f349f5f7f585cf5b3b10c51"; # no-renovate: updated by hand, see above
      }
      # Emulators EmuDeck installed: kept as a way back until RetroDECK has proven itself.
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
      # Browser, opened from the Steam menu by decky-browser-menu/.
      "com.brave.Browser"
      # Voice chat.
      "dev.vencord.Vesktop"
      # Moonlight client for beast's Sunshine (hosts/beast/sunshine.nix): streams games
      # Steam Remote Play can't (vodka/umu).
      "com.moonlight_stream.Moonlight"
    ];
  };
}
