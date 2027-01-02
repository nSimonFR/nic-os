{
  config,
  lib,
  pkgs,
  inputs,
  username,
  homepageUrl,
  ...
}:
let
  zenHomepage = import ../../shared/zen-homepage.nix { inherit pkgs homepageUrl; };
in
{
  imports = [
    ../../shared/kdeconnect-home.nix
    inputs.zen-browser.homeModules.twilight
    inputs.nix-flatpak.homeManagerModules.nix-flatpak
    ./packages.nix
    ./audio.nix
    ./tender.nix
    ../../home/onecli.nix
  ];

  # Trusk MCP tokens (Datadog, Postgres) and the claude.ai-connector ones: no MCP
  # on beast reads them, its MCPs come from Aperture (home/mcp.nix).
  nic.userSecretsSkip = [ "mcp-secrets" ];

  # Grant RSILauncher access to:
  # - /nix/store:ro  so Wine can load NPClient64.dll from its nix store path
  # - /run/current-system:ro  so Z:/run/current-system/sw/libexec/opentrack/ is reachable inside the sandbox
  # The Flatpak already has shared=ipc which covers POSIX shared memory for the TrackIR file mapping.
  home.activation.rsiLauncherFlatpakOverrides = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    $DRY_RUN_CMD mkdir -p /home/${username}/.cache/nvidia-shader-cache/star-citizen
    ${pkgs.flatpak}/bin/flatpak override --user io.github.mactan_sc.RSILauncher \
      --filesystem=/nix/store:ro \
      --filesystem=/run/current-system:ro \
      --filesystem=/home/${username}/mangohud-logs \
      --filesystem=/home/${username}/.cache/nvidia-shader-cache/star-citizen \
      --filesystem=xdg-config/MangoHud:ro \
      --nofilesystem=/run/opengl-driver \
      --env=__GL_SHADER_DISK_CACHE_PATH=/home/${username}/.cache/nvidia-shader-cache/star-citizen \
      --talk-name=com.feralinteractive.GameMode

  '';

  # Plex HTPC inherits both variables from the session, but its flatpak runtime has neither
  # Adwaita-Dark nor qt5ct: the QML engine fails to load and the app segfaults.
  home.activation.plexHtpcFlatpakOverrides = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${pkgs.flatpak}/bin/flatpak override --user tv.plex.PlexHTPC \
      --unset-env=QT_STYLE_OVERRIDE \
      --unset-env=QT_QPA_PLATFORMTHEME
  '';

  services.flatpak.remotes = [
    {
      name = "RSILauncher";
      location = "https://mactan-sc.github.io/rsilauncher/RSILauncher.flatpakrepo";
    }
  ];

  services.flatpak.packages = [
    {
      appId = "io.github.mactan_sc.RSILauncher";
      origin = "RSILauncher";
    }
    {
      # Branch pinned to RSILauncher's runtime: unpinned, `flatpak install --noninteractive`
      # fails on "Multiple refs match" and the install service loops.
      appId = "org.freedesktop.Platform.VulkanLayer.MangoHud//25.08";
      origin = "flathub";
    }
    {
      appId = "tv.plex.PlexHTPC";
      origin = "flathub";
    }
  ];

  # Desktop control of beast's own Hyprland session (wrapper from computer-use.nix).
  programs.claude-code.mcpServers.computer-use = {
    type = "stdio";
    command = "/run/current-system/sw/bin/computer-use-mcp";
    args = [ "mcp" ];
  };

  # On-demand remote desktop, never auto-started. From a Mac:
  #   ssh -L 6080:127.0.0.1:6080 nsimon@beast.gate-mintaka.ts.net systemctl --user start novnc
  # then http://localhost:6080/vnc.html; `systemctl --user stop novnc wayvnc` when done.
  # macOS Screen Sharing times out against wayvnc, hence noVNC in the browser.
  services.wayvnc = {
    enable = true;
    settings = {
      address = "127.0.0.1";
      port = 5900;
    };
  };
  # Pin the first Wayland socket (wayvnc can start before the session env is imported).
  systemd.user.services.wayvnc.Service.Environment = [ "WAYLAND_DISPLAY=wayland-1" ];
  systemd.user.services.novnc = {
    Unit = {
      Description = "noVNC web client for wayvnc";
      Requires = [ "wayvnc.service" ];
      After = [ "wayvnc.service" ];
    };
    Service.ExecStart = "${lib.getExe' pkgs.python3Packages.websockify "websockify"} --web=${pkgs.novnc}/share/webapps/novnc 127.0.0.1:6080 127.0.0.1:5900";
  };

  programs.zsh.zplug.plugins = [
    { name = "MichaelAquilina/zsh-auto-notify"; }
  ];

  home.packages = [
    (lib.hiPrio (pkgs.btop.override { cudaSupport = true; }))
    (pkgs.callPackage ../../pkgs/desktop/hypr-alttab.nix { })
    # The homepage over wallpaper.png, under every window (started in hyprland.lua).
  ];

  # The daemon outlives upgrades; the next Super+Tab starts the new build.
  home.activation.restartHyprAlttab = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    $DRY_RUN_CMD ${pkgs.procps}/bin/pkill -u ${username} -f '\.hypr-alttab-wrapped' || true
  '';

  # Super+Tab switcher; released Super commits the selection.
  xdg.configFile."hypr-alttab/config.ini".text = ''
    [general]
    modifier = super
  '';

  home = {
    inherit username;
    homeDirectory = "/home/${username}";

    sessionVariables = {
      QT_STYLE_OVERRIDE = "Adwaita-Dark";
      QT_QPA_PLATFORMTHEME = "qt5ct";

      # Make Electron apps (Cursor, Discord, Slack, etc.) use native Wayland
      # This fixes clipboard copy/paste between Electron apps and Wayland
      ELECTRON_OZONE_PLATFORM_HINT = "auto";
      NIXOS_OZONE_WL = "1";

      # Bitwarden/Vaultwarden SSH agent (desktop app)
      SSH_AUTH_SOCK = "$HOME/.bitwarden-ssh-agent.sock";

      # Vulkan shader cache size (increase from default ~1GB to 10GB)
      "MESA_SHADER_CACHE_MAX_SIZE" = "10G";
      "MESA_DISK_CACHE_MAX_SIZE" = "10G";

      # NVIDIA shader cache size (10GB = 10737418240 bytes)
      "__GL_SHADER_DISK_CACHE" = "1";
      "__GL_SHADER_DISK_CACHE_SIZE" = "10737418240";
      "__GL_SHADER_DISK_CACHE_SKIP_CLEANUP" = "1";

      # Wine sync (ESync/FSync) - improves game performance
      "WINEESYNC" = "1";
      "WINEFSYNC" = "1";
    };

    pointerCursor = {
      enable = true;
      gtk.enable = true;
      package = pkgs.bibata-cursors;
      name = "Bibata-Modern-Classic";
      size = 16;
    };
  };

  gtk = {
    enable = true;
    colorScheme = "dark";

    theme = {
      package = pkgs.flat-remix-gtk;
      name = "Flat-Remix-GTK-Grey-Darkest";
    };
    # Pin the pre-26.05 default (gtk4 follows gtk.theme) until home.stateVersion moves.
    gtk4.theme = config.gtk.theme;

    iconTheme = {
      package = pkgs.adwaita-icon-theme;
      name = "Adwaita";
    };

    font = {
      name = "Fira Code Nerd Font";
      size = 11;
    };
  };

  qt = {
    enable = true;
    platformTheme.name = "qt5ct";
    style.name = "Adwaita-Dark";
  };

  wayland.windowManager.hyprland = {
    enable = true;
    configType = "lua";
    extraConfig = builtins.readFile ./dotfiles/hypr/hyprland.lua;
  };

  # services.xembed-sni-proxy.enable = true;

  services.hyprpaper = {
    enable = true;
    # hyprpaper 0.8 dropped `preload` and `wallpaper=mon,path`; it wants blocks.
    settings = {
      ipc = "on";
      wallpaper =
        map
          (monitor: {
            inherit monitor;
            path = "/home/${username}/wallpaper.png";
            fit_mode = "cover";
          })
          [
            "desc:LG Electronics 38GN950 008NTKFBE741"
            "desc:Acer Technologies GN246HL LW3EE0058532"
          ];
    };
  };

  programs.zen-browser = {
    enable = true;
    policies = {
      DisableAppUpdate = true;
      DisableTelemetry = true;
    }
    // zenHomepage.policies;
  };
  # Ctrl+T shows the homepage (shared/zen-homepage.nix), and a restart returns to
  # the last tab instead of adding one more homepage tab. Zen reads user.js at
  # every start; profile folders have random names.
  home.activation.zenUserJs = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    for p in "$HOME"/.config/zen/*/prefs.js; do
      [ -e "$p" ] || continue
      run install -m 644 ${pkgs.writeText "zen-user.js" ''
        user_pref("zen.urlbar.replace-newtab", false);
        user_pref("zen.workspaces.continue-where-left-off", true);
      ''} "''${p%/*}/user.js"
    done
  '';

  # XDG portal is enabled at the system level in configuration.nix

  home.file."wallpaper.png".source = ./dotfiles/wallpaper.png;

  # Cache GPG passphrase for ~400 days so git commit signing doesn't prompt every time
  home.file.".gnupg/gpg-agent.conf".text = ''
    default-cache-ttl 2592000
    max-cache-ttl 2592000
  '';

  xdg.configFile."hypr/hypridle.conf".source = ./dotfiles/hypr/hypridle.conf;
  xdg.configFile."hypr/hyprlock.conf".source = ./dotfiles/hypr/hyprlock.conf;
  xdg.configFile."dunst/dunstrc".source = ./dotfiles/dunstrc;
  xdg.configFile."MangoHud/MangoHud.conf".source = ./dotfiles/MangoHud.conf;
  xdg.configFile."alacritty/alacritty.toml".source = ./dotfiles/alacritty.toml;
  # Ghostty config is managed in shared home/default.nix via xdg.configFile

  # MangoHud config for RSILauncher Flatpak (reads from Flatpak-specific XDG_CONFIG_HOME)
  home.file.".var/app/io.github.mactan_sc.RSILauncher/config/MangoHud/MangoHud.conf".source =
    ./dotfiles/MangoHud.conf;
  # Override the flatpak-exported desktop entry to launch with gamemode.
  # Must use xdg.dataFile (→ $XDG_DATA_HOME/applications/) rather than
  # xdg.desktopEntries (→ home-manager profile in $XDG_DATA_DIRS) because the
  # Flatpak-exported entry appears earlier in $XDG_DATA_DIRS and would otherwise
  # take precedence over the home-manager profile path.
  xdg.dataFile."applications/io.github.mactan_sc.RSILauncher.desktop".text = ''
    [Desktop Entry]
    Categories=Game
    Comment=RSI Launcher
    Exec=flatpak run --command=gamemoderun io.github.mactan_sc.RSILauncher rsi-run
    GenericName=RSI Launcher
    Icon=io.github.mactan_sc.RSILauncher
    Keywords=Star Citizen;StarCitizen;
    Name=RSI Launcher
    StartupNotify=true
    Terminal=false
    Type=Application
    Version=1.5
    X-Flatpak=io.github.mactan_sc.RSILauncher
    X-Flatpak-Tags=proprietary;
  '';

  xdg.configFile."rofi-rbw.rc".source = ./dotfiles/rofi-rbw.rc;

  xdg.configFile."rofi" = {
    source = ./dotfiles/rofi;
    recursive = true;
  };

  xdg.configFile."waybar" = {
    source = ./dotfiles/waybar;
    recursive = true;
  };

  # Shared clipboard with the other machines (shared/kdeconnect-home.nix).
  nic.kdeconnect = {
    enable = true;
    host = "beast";
    imagePaste = true;
  };
}
