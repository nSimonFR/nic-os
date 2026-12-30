# Single-player emulated games keep one save per Steam account; party games stay shared.
# Re-run on every Steam login (loginusers.vdf or registry.vdf rewrite). README: "Per-account saves".
{ lib, pkgs, ... }:
let
  # Steam AccountNames; the first is used when no one is logged in.
  accounts = [
    "wycer"
    "hexaphrodite"
  ];
  # Accounts whose games count for the RetroAchievements login set in RetroArch
  # (Nico's); RetroArch's achievements are off for every other account.
  cheevosAccounts = [ "wycer" ];
  # RetroArch games split before every RetroArch game was: core folder / ROM file name
  # without extension. Their saves sit unsorted in retroarch/saves; a new game needs no line.
  retroarch = [
    "mGBA/Pokemon - Emerald" # vanilla ROM + cheats (README: ROM hacks and RetroAchievements)
    "gpSP/Pokemon - Emerald" # trades over netplay (README: Pokémon trades)
    "mGBA/The Urbz - Sims in the City (Europe)"
  ];
  # Dolphin game IDs (dolphin-tool header -i <rom>).
  gamecube = [
    "GM8P01" # Metroid Prime
    "GZ2P01" # Zelda: Twilight Princess
    "GAFP01" # Animal Crossing
    "GLMP01" # Luigi's Mansion
    "G8MP01" # Paper Mario: The Thousand-Year Door
    "GC6P01" # Pokémon Colosseum
  ];
  wii = [
    "RMGP01" # Super Mario Galaxy
    "SB4P01" # Super Mario Galaxy 2
  ];

  array = name: list: "${name}=(${lib.escapeShellArgs list})";
  perUserSaves = pkgs.writeShellApplication {
    name = "nic-per-user-saves";
    runtimeInputs = with pkgs; [
      coreutils
      gawk
      gnugrep
      gnused
      procps
    ];
    text = ''
      ${array "ACCOUNTS" accounts}
      ${array "RETROARCH" retroarch}
      ${array "GAMECUBE" gamecube}
      ${array "WII" wii}
      ${builtins.readFile ./per-user-saves.sh}
    '';
  };
  retroarchCheevos = pkgs.writeShellApplication {
    name = "nic-retroarch-cheevos";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gnugrep
      gnused
      procps
    ];
    text = ''
      ${array "CHEEVOS_ACCOUNTS" cheevosAccounts}
      ${builtins.readFile ./retroarch-cheevos.sh}
    '';
  };
in
{
  home.packages = [
    perUserSaves
    retroarchCheevos
  ];

  systemd.user.services.nic-per-user-saves = {
    Unit = {
      Description = "Point per-account game saves at the logged-in Steam account";
      # Steam rewrites its login files ~5 times within 2 s at login; the default
      # start limit failed this unit and, with it, the path unit watching for switches.
      StartLimitIntervalSec = 0;
    };
    Service = {
      Type = "oneshot";
      ExecStart = lib.getExe perUserSaves;
      ExecStartPost = lib.getExe retroarchCheevos;
    };
    Install.WantedBy = [ "default.target" ];
  };
  # Achievements need the network: re-check when DNS changes (Wi-Fi up or down) and
  # every 2 min, since the setting is only read when RetroArch starts.
  systemd.user.services.nic-retroarch-cheevos = {
    Unit.Description = "Turn RetroArch achievements on only while online";
    Service = {
      Type = "oneshot";
      ExecStart = lib.getExe retroarchCheevos;
    };
  };
  systemd.user.paths.nic-retroarch-cheevos = {
    Unit.Description = "Watch for a network change";
    Path.PathChanged = "/run/NetworkManager/resolv.conf";
    Install.WantedBy = [ "paths.target" ];
  };
  systemd.user.timers.nic-retroarch-cheevos = {
    Unit.Description = "Re-check connectivity for RetroArch achievements";
    Timer = {
      OnBootSec = "30s";
      OnUnitActiveSec = "2min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
  systemd.user.paths.nic-per-user-saves = {
    Unit.Description = "Watch for a Steam account switch";
    # loginusers.vdf changes at offline logins too; registry.vdf only once online.
    Path.PathChanged = [
      "%h/.local/share/Steam/config/loginusers.vdf"
      "%h/.steam/registry.vdf"
      # RetroDECK set up, or reset: per-game settings have to be written again.
      "%h/.var/app/net.retrodeck.retrodeck/config/retrodeck/.lock"
    ];
    Install.WantedBy = [ "paths.target" ];
  };

  home.activation.perUserSaves = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${lib.getExe perUserSaves}
    run ${lib.getExe retroarchCheevos}
  '';
}
