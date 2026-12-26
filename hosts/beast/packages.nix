{
  config,
  pkgs,
  inputs,
  ...
}:
let
  # no-renovate: temporary floor until nixpkgs' proton-ge-bin reaches 11-16; drop it then, don't bump it.
  vodkaProton = pkgs.proton-ge-bin.overrideAttrs {
    version = "GE-Proton11-16";
    src = pkgs.fetchzip {
      url = "https://github.com/GloriousEggroll/proton-ge-custom/releases/download/GE-Proton11-16/GE-Proton11-16-x86_64.tar.gz";
      hash = "sha256-AIv3wdmorDzC0usW8A2slIDKfGvUGHWm1w0TmFEudWo=";
    };
  };
  # TODO
  waylandOverride =
    pkg: attrs:
    pkg.overrideAttrs (
      old:
      attrs
      // {
        configureFlags = (old.configureFlags or [ ]) ++ [
          "--enable-wayland-ime"
          "--enable-features=UseOzonePlatform"
          "--ozone-platform=wayland"
        ];
        doCheck = false;
      }
    );
in
{
  home.packages = with pkgs; [
    bitwarden-desktop
    rbw
    pinentry-gnome3
    pinentry-rofi
    rofi-rbw-wayland
    bemoji
    cinny-desktop
    cliphist
    libnotify
    dconf
    docker_29
    dualsensectl
    dunst
    ghostty
    goverlay
    hypridle
    hyprlock
    hyprpaper
    hyprshot
    hyprsunset
    kubernetes-helm
    lxqt.lxqt-policykit
    mangohud
    mpv
    qbittorrent
    fastfetch
    papirus-icon-theme
    pavucontrol
    pipewire
    prismlauncher
    rofi
    slack
    (waylandOverride spotify { withWayland = true; })
    wev
    waybar
    wireplumber
    wl-clipboard
    xeyes

    # ISO mounting / reading
    cdrtools
    p7zip

    # vesktop
    # webcord
    (discord.override {
      withOpenASAR = true;
      withVencord = true;
      # Its GPU process wedged the NVIDIA GSP (Xid 175) on 2026-12-06.
      commandLineArgs = "--disable-gpu";
    })

    (pkgs.lutris.override {
      extraPkgs = pkgs: [
        pkgs.wineWow64Packages.waylandFull # cached; wineWowPackages (deprecated) is not
        pkgs.winetricks
        pkgs.proton-ge-bin
        pkgs.gamescope
        pkgs.gamemode
      ];
    })

    # Vodka Continued (git.gtahub.st/ClemEsBot1/vodka-continued, the fork that took over from
    # skuza's VODKA): the portable archive is unpacked by hand in ~/Games/vodka;
    # this runs its linux/ scripts through umu with a Nix GE-Proton, which they
    # can't find on their own (it isn't under ~/.local/share/Steam).
    # Pinned to GE-Proton11-16: the vkd3d-proton in 11-12 crashes GTA VI at shader
    # compilation (dxil-spirv insert_phi null read, then invalid SPIR-V the NVIDIA
    # driver aborts on); 11-16 (vkd3d-proton v3.1-102) compiles all ~58k pipelines.
    # Drop the override once pkgs.proton-ge-bin is at least 11-16.
    (pkgs.writeShellApplication {
      name = "vodka";
      runtimeInputs = [
        pkgs.umu-launcher
        pkgs.cabextract
        pkgs.curl
      ];
      text = ''
        export PROTONPATH=''${PROTONPATH:-${vodkaProton.steamcompattool}}
        dir=''${VODKA_DIR:-$HOME/Games/vodka}
        if [[ ''${1:-} == setup ]]; then
          shift
          exec bash "$dir/linux/setup.sh" "$@"
        fi
        exec bash "$dir/linux/run.sh" "$@"
      '';
    })

    inputs.nix-citizen.packages.${pkgs.stdenv.hostPlatform.system}.rsi-launcher
  ];

}
