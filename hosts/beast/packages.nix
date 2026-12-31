{
  config,
  pkgs,
  inputs,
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
    dconf
    docker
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

    (pkgs.writeShellApplication {
      name = "beast-hibernate";
      runtimeInputs = with pkgs; [
        bitwarden-desktop
        coreutils
        gnugrep
        procps
        systemd
        util-linux
      ];
      text = builtins.readFile ./hibernate.sh;
    })

    # Vodka Continued (git.gtahub.st/ClemEsBot1/vodka-continued, the fork that took over from
    # skuza's VODKA): the portable archive is unpacked by hand in ~/Games/vodka;
    # this runs its linux/ scripts through umu with a Nix GE-Proton, which they
    # can't find on their own (it isn't under ~/.local/share/Steam).
    # Needs GE-Proton11-16 or later: the vkd3d-proton in 11-12 crashes GTA VI at shader
    # compilation (dxil-spirv insert_phi null read, then invalid SPIR-V the NVIDIA
    # driver aborts on); 11-16 (vkd3d-proton v3.1-102) compiles all ~58k pipelines.
    (pkgs.writeShellApplication {
      name = "vodka";
      runtimeInputs = [
        pkgs.umu-launcher
        pkgs.cabextract
        pkgs.curl
      ];
      text = ''
        export PROTONPATH=''${PROTONPATH:-${pkgs.proton-ge-bin.steamcompattool}}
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
