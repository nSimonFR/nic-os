# Per-machine macOS state a fresh install loses (docs/mac-transfer.md).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  home = config.home.homeDirectory;
  cfg = pkgs.writeText "mac-desktop.json" (
    builtins.toJSON {
      # Started when not running: their own login items need a first manual launch.
      loginApps =
        map (a: "/Applications/${a}.app") [
          "Thaw"
          "Raycast"
          "Rocket"
          "Maccy"
          "TailmuxBar"
          "MacMediaKeyForwarder"
          "Amphetamine"
          "Aware"
          "Keybase"
          "Nextcloud"
          "Bitwarden"
        ]
        ++ [ "${home}/Applications/Home Manager Apps/T3 Code (Beta).app" ];
      # Bundle id → desktop number; macOS keys bindings by desktop UUIDs, new on each Mac.
      spaceBindings = {
        "com.t3tools.t3code" = 2;
        "com.apple.terminal" = 3;
        "com.googlecode.iterm2" = 3;
        "com.mitchellh.ghostty" = 3;
        "com.linear" = 4;
        "com.spotify.client" = 6;
        "com.readdle.sparkdesktop.appstore" = 7;
        "ru.keepcoder.telegram" = 7;
        "com.apple.mobilesms" = 8;
        "in.cinny.app" = 8;
        "net.whatsapp.whatsapp" = 8;
        "com.bitwarden.desktop" = 10;
        "com.valvesoftware.steam" = 13;
      };
      desktopCount = 14;
      browser = "zen"; # `defaultbrowser` name
    }
  );
  script =
    name:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = [
        pkgs.jq
        pkgs.defaultbrowser
      ];
      text = builtins.readFile ./scripts/${name}.sh;
    };
  # Bake the config in, so `mac-desktop-setup` / `mac-doctor` need no argument.
  withCfg = name: pkgs.writeShellScriptBin name ''exec ${lib.getExe (script name)} ${cfg} "$@"'';
in
{
  home.packages = [
    # Runs the launchd job, never the script itself: apps opened from a T3 agent's
    # shell are SIGKILLed by T3 later (seen 09/12, "sent by T3 Code").
    (pkgs.writeShellScriptBin "mac-desktop-setup" ''
      exec launchctl kickstart "gui/$(id -u)/org.nix-community.home.desktop-setup"
    '')
    (withCfg "mac-doctor")
    # Run on both Macs and diff: every line copied or dropped on purpose.
    (pkgs.writeShellScriptBin "mac-app-inventory" ''
      du -sk "$HOME/Library/"{"Application Support",Containers,"Group Containers"}/* 2>/dev/null | sed "s#$HOME/Library/##"
      ls /Applications
      defaults domains | tr ',' '\n' | sed 's/^ //'
    '')
  ];

  launchd.agents = {
    # A new config is a new plist, so it reruns after a deploy changes it.
    desktop-setup = {
      enable = true;
      config = {
        ProgramArguments = [ "${withCfg "mac-desktop-setup"}/bin/mac-desktop-setup" ];
        RunAtLoad = true;
        StandardOutPath = "${home}/Library/Logs/mac-desktop-setup.log";
        StandardErrorPath = "${home}/Library/Logs/mac-desktop-setup.log";
      };
    };

    # One started from a sandboxed agent shell can't write the Keychain, so "Save in
    # Keychain" silently did nothing (09/12). No-op while it runs.
    gpg-agent-launch = {
      enable = true;
      config = {
        ProgramArguments = [
          "${pkgs.gnupg}/bin/gpgconf"
          "--launch"
          "gpg-agent"
        ];
        RunAtLoad = true;
        StartInterval = 300;
        AbandonProcessGroup = true; # the daemon outlives gpgconf
      };
    };
  };
}
