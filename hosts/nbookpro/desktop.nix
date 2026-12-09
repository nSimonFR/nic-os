# Per-machine macOS state a fresh install loses: login apps, default browser,
# Spaces app assignments, gpg-agent, stable code signing, and `mac-doctor` to
# check it all after a move (docs/mac-transfer.md).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  home = config.home.homeDirectory;
  hmApps = "${home}/Applications/Home Manager Apps";

  # Started at login when not running. Most register their own login item too,
  # but only after a first manual launch and a click in their settings.
  loginApps = [
    "/Applications/Thaw.app"
    "/Applications/Raycast.app"
    "/Applications/Rocket.app"
    "/Applications/Maccy.app"
    "/Applications/TailmuxBar.app"
    "/Applications/MacMediaKeyForwarder.app"
    "/Applications/Amphetamine.app"
    "/Applications/Aware.app"
    "/Applications/Keybase.app"
    "/Applications/Nextcloud.app"
    "/Applications/Bitwarden.app"
    "${hmApps}/T3 Code (Beta).app"
  ];

  # Desktop number (Mission Control order, main display) → bundle ids.
  # macOS keys the bindings by each desktop's UUID, which a new Mac regenerates.
  spaceBindings = {
    "2" = [ "com.t3tools.t3code" ];
    "3" = [
      "com.apple.terminal"
      "com.googlecode.iterm2"
      "com.mitchellh.ghostty"
    ];
    "4" = [ "com.linear" ];
    "6" = [ "com.spotify.client" ];
    "7" = [
      "com.readdle.sparkdesktop.appstore"
      "ru.keepcoder.telegram"
    ];
    "8" = [
      "com.apple.mobilesms"
      "in.cinny.app"
      "net.whatsapp.whatsapp"
    ];
    "10" = [ "com.bitwarden.desktop" ];
    "13" = [ "com.valvesoftware.steam" ];
  };
  desktopCount = 14;
  browser = "zen"; # `defaultbrowser` name (last part of the bundle id)

  # Self-signed code-signing certificate in the login keychain (docs/mac-transfer.md).
  # With it, TCC grants on these apps and binaries survive rebuilds; without it
  # they stay ad-hoc signed and every new build asks again.
  signingIdentity = "nic-os local code signing";
  signedPaths = [
    "${hmApps}/T3 Code (Beta).app"
    # Stable copy made by mautrix-imessage.nix (Full Disk Access).
    "${home}/.local/libexec/mautrix-imessage/mautrix-imessage"
  ];

  desktopSetup = pkgs.writeShellApplication {
    name = "mac-desktop-setup";
    runtimeInputs = [
      pkgs.jq
      pkgs.defaultbrowser
    ];
    text = builtins.readFile ./scripts/mac-desktop-setup.sh;
  };
  desktopArgs = [
    "${pkgs.writeText "mac-desktop.json" (
      builtins.toJSON {
        inherit
          loginApps
          spaceBindings
          desktopCount
          browser
          ;
      }
    )}"
  ];

  codesignApps = pkgs.writeShellApplication {
    name = "mac-codesign";
    text = builtins.readFile ./scripts/mac-codesign.sh;
  };

  doctor = pkgs.writeShellApplication {
    name = "mac-doctor";
    runtimeInputs = [
      pkgs.jq
      pkgs.defaultbrowser
    ];
    text = builtins.readFile ./scripts/mac-doctor.sh;
  };
in
{
  home.packages = [
    desktopSetup
    codesignApps
    # Run on both Macs and diff: every line copied or dropped on purpose.
    (pkgs.writeShellApplication {
      name = "mac-app-inventory";
      text = ''
        for d in "Application Support" Containers "Group Containers"; do
          du -sk "$HOME/Library/$d"/* 2>/dev/null | sed "s#$HOME/Library/##" || true
        done
        ls /Applications
        defaults domains | tr ',' '\n' | sed 's/^ //'
      '';
    })
    (pkgs.writeShellScriptBin "mac-doctor" ''
      exec ${lib.getExe doctor} ${lib.escapeShellArgs desktopArgs} ${lib.escapeShellArg signingIdentity} "$@"
    '')
  ];

  launchd.agents = {
    # Login apps, default browser, Spaces bindings. Also runs when a deploy changes
    # the list (new plist → reload). By hand: `mac-desktop-setup <json>`.
    desktop-setup = {
      enable = true;
      config = {
        ProgramArguments = [ (lib.getExe desktopSetup) ] ++ desktopArgs;
        RunAtLoad = true;
        StandardOutPath = "${home}/Library/Logs/mac-desktop-setup.log";
        StandardErrorPath = "${home}/Library/Logs/mac-desktop-setup.log";
      };
    };

    # gpg-agent started by launchd, not by whichever process signs first: one
    # started from a sandboxed agent shell can't write the Keychain, so pinentry's
    # "Save in Keychain" silently did nothing (09/12). `--launch` is a no-op when
    # it runs; the interval restarts it after a `gpgconf --kill`.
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
        # The daemon forks away from gpgconf; launchd would kill it with the job.
        AbandonProcessGroup = true;
      };
    };

    # Re-signs signedPaths with the local identity, in the login session (activation
    # runs as root, where the login keychain is out of reach). WatchPaths fire when
    # a deploy replaces a binary; already-signed paths are skipped.
    codesign = {
      enable = true;
      config = {
        ProgramArguments = [
          (lib.getExe codesignApps)
          signingIdentity
        ]
        ++ signedPaths;
        WatchPaths = [
          "${hmApps}/T3 Code (Beta).app/Contents/MacOS"
          "${home}/.local/libexec/mautrix-imessage"
        ];
        RunAtLoad = true;
        StartInterval = 3600;
        StandardOutPath = "${home}/Library/Logs/mac-codesign.log";
        StandardErrorPath = "${home}/Library/Logs/mac-codesign.log";
      };
    };
  };
}
