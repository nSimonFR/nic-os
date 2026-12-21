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
  # RetroArch core folder / ROM file name without extension.
  retroarch = [
    "mGBA/Pokemon - Emerald" # vanilla ROM + cheats (README: ROM hacks and RetroAchievements)
    "gpSP/Pokemon - Emerald" # trades over netplay (README: Pokémon trades)
    "Gambatte/ucity"
  ];
  # Dolphin game IDs (dolphin-tool header -i <rom>).
  gamecube = [ "GM8P01" ]; # Metroid Prime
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
      ${array "CHEEVOS_ACCOUNTS" cheevosAccounts}
      ${array "RETROARCH" retroarch}
      ${array "GAMECUBE" gamecube}
      ${array "WII" wii}
      ${builtins.readFile ./per-user-saves.sh}
    '';
  };
in
{
  home.packages = [ perUserSaves ];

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
    };
    Install.WantedBy = [ "default.target" ];
  };
  systemd.user.paths.nic-per-user-saves = {
    Unit.Description = "Watch for a Steam account switch";
    # loginusers.vdf changes at offline logins too; registry.vdf only once online.
    Path.PathChanged = [
      "%h/.local/share/Steam/config/loginusers.vdf"
      "%h/.steam/registry.vdf"
    ];
    Install.WantedBy = [ "paths.target" ];
  };

  home.activation.perUserSaves = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${lib.getExe perUserSaves}
  '';
}
