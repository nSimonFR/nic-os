{
  pkgs,
  lib,
  config,
  host,
  ...
}:
{
  imports = [
    ../shared/agenix.nix
    ./packages.nix
    ./zsh.nix
    ./atuin.nix
    ./claude.nix
    ./mac-clipboard.nix
    ./mcp.nix
    ./ssh.nix
    ./wakatime.nix
    ./worktree-gc.nix
    ./editors.nix
    ./pi-coding-agent
    ./rtk
  ];

  fonts.fontconfig.enable = true;

  home.stateVersion = "25.11";
  programs.home-manager.enable = true;

  # The authoritative profile first: under the NixOS module that is
  # /etc/profiles/per-user/<user>, and a stale standalone profile ahead of it shadows every
  # upgrade (rpi5's atuin, 2026-08). The standalone path stays second for the few binaries
  # that live only there (`home-manager`, `code`).
  home.sessionPath = [
    "${config.home.profileDirectory}/bin"
    "$HOME/.local/state/nix/profiles/home-manager/home-path/bin"
  ];

  # gh reports usage to cafe.github.com, which Blocky lets through. Not DO_NOT_TRACK for
  # everything: Claude Code reads it too, and behaves differently with telemetry off.
  home.sessionVariables.GH_TELEMETRY = "false";

  xdg.enable = true;
  xdg.configFile."git/config".source = ./dotfiles/git/gitconfig;
  xdg.configFile."git/config-shared".source = ./dotfiles/git/gitconfig-shared;
  xdg.configFile."git/ignore".source = ./dotfiles/git/gitignore;
  xdg.configFile."jj/config.toml".source = ./dotfiles/jj/config.toml;
  xdg.configFile."tmux/tmux.conf".source = ./dotfiles/tmux.conf;
  xdg.configFile."mpv/mpv.conf".source = ./dotfiles/mpv.conf;
  xdg.configFile."btop/btop.conf".source = ./dotfiles/btop.conf;
  xdg.configFile."ghostty/config".source = ./dotfiles/ghostty;

  # Editors (VS Code, Cursor, Zed, Vim) live in ./editors.nix.

  # Star Citizen (Flatpak RSI launcher) — BeAsT only. This module is imported by
  # every host, so without the gate the headless Pi and the Mac both got a
  # launcher config plus two symlinks into a Wine prefix that does not exist
  # there (the two mkOutOfStoreSymlinks are dangling on those hosts by
  # construction — nothing ever creates the prefix).
  home.file = lib.optionalAttrs host.runsStarCitizen {
    ".var/app/io.github.mactan_sc.RSILauncher/config/starcitizen-lug/launcher.cfg".source =
      ./dotfiles/star-citizen/launcher.cfg;

    # SC-writable files: symlinked directly to the repo via mkOutOfStoreSymlink so
    # SC writes back to the versioned files. Just git commit after SC updates them.
    ".var/app/io.github.mactan_sc.RSILauncher/data/prefix/drive_c/Program Files/Roberts Space Industries/StarCitizen/LIVE/user.cfg".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/dotfiles/star-citizen/user.cfg";

    ".var/app/io.github.mactan_sc.RSILauncher/data/prefix/drive_c/Program Files/Roberts Space Industries/StarCitizen/LIVE/user/client/0/controls/mappings/layout_NICO_exported.xml".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/dotfiles/star-citizen/layout_NICO_exported.xml";
  };
}
