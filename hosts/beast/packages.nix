{
  config,
  pkgs,
  inputs,
  unstablePkgs,
  ...
}:
let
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
    unstablePkgs.code-cursor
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
    fuseiso
    cdrtools
    p7zip

    # vesktop
    # webcord
    (discord.override {
      withOpenASAR = true;
      withVencord = true;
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

    inputs.nix-citizen.packages.${pkgs.stdenv.hostPlatform.system}.rsi-launcher
  ];

}
