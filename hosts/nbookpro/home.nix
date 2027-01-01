{
  lib,
  pkgs,
  username,
  inputs,
  unstablePkgs,
  ...
}:
{
  imports = [
    ../../shared/kdeconnect-home.nix
    ./applications-patch.nix
    ./keep-awake.nix
    ./linear-t3-relay.nix
    ./mautrix-imessage.nix
    ./shortcuts-backup.nix
    ./desktop.nix
    ./entire-brain.nix
    ./sudo-agent-forward.nix
    ../../home/onecli.nix
    ./rex.nix
    ./beszel-agent.nix
    ./wifivault.nix
    ./symbolic-hotkeys.nix
    ./zen.nix
    ./meet-headset.nix
    ./tailmux-dns.nix
    ./taildrop-receive.nix
    ./t3-settle-retro.nix
    ./vorssaint.nix
    ../../shared/t3-keybindings.nix
  ];

  # The Mac's Claude logins live in the Keychain, one per account dir (home/claude.nix).
  nic.userSecretsSkip = [
    "claude-token-perso"
    "claude-token-trusk"
  ];

  home = {
    inherit username;
    homeDirectory = "/Users/${username}";

    # T3 Code desktop with the Issues page; replaces the manually installed nightly.
    packages = [
      pkgs.t3code-desktop
      pkgs.fd
      pkgs.bat
      pkgs.delta # git's pager, set below
      # `, tool` runs any nixpkgs tool once, from a prebuilt index.
      inputs.nix-index-database.packages.${pkgs.stdenv.hostPlatform.system}.comma-with-db
      pkgs.cinny-desktop # Matrix client for the rpi5 homeserver (:4040)
      pkgs.findmy # my Find My tags (Steam Deck, beast, rpi5)
      (pkgs.callPackage ../../pkgs/cli/beast-wake { lanHost = "rpi5"; }) # WOL hops through the rpi5
      (pkgs.writeShellApplication {
        name = "entire-trusk-enable";
        runtimeInputs = [
          (pkgs.callPackage ../../pkgs/cli/entire.nix { })
          pkgs.git
          pkgs.jq
        ];
        text = builtins.readFile ./scripts/entire-trusk-enable.sh;
      })
      (pkgs.writeShellApplication {
        name = "emerald-trade"; # Pokémon trades with the Deck (steamdeck README)
        runtimeInputs = [
          pkgs.curl
          pkgs.unzip
        ];
        text = builtins.readFile ./scripts/emerald-trade.sh;
      })
    ];

    sessionVariables = {
      SSH_AUTH_SOCK = "$HOME/.bitwarden-ssh-agent.sock";
    };
  };

  # gpg-agent's defaults (10 min, 2 h max) re-prompted on nearly every signed commit.
  # Ticking "Save in Keychain" in pinentry-mac also skips the prompt after a reboot.
  home.file.".gnupg/gpg-agent.conf".text = ''
    default-cache-ttl 86400
    max-cache-ttl 604800
  '';

  # Included by home/dotfiles/git/gitconfig.
  xdg.configFile."git/config-host".text = ''
    [core]
      pager = delta
    [interactive]
      diffFilter = delta --color-only
    [delta]
      navigate = true
  '';

  # Stable path for the Dock's Nextcloud stack: the client's CloudStorage folder name
  # carries the server and account name.
  home.activation.nextcloudLink = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    for d in "$HOME"/Library/CloudStorage/Nextcloud-*; do
      [ -d "$d" ] && run ln -sfn "$d" "$HOME/Nextcloud"
      break
    done
  '';

  # AirPlay Receiver off: it listens on *:5000 and *:7000. "Reciever" is Apple's spelling.
  targets.darwin.currentHostDefaults."com.apple.controlcenter".AirplayRecieverEnabled = false;

  # Caps Lock → Escape on the built-in keyboard (vendor-product 0-0), stored the way
  # System Settings → Keyboard → Modifier Keys does: macOS reapplies it at login and wake.
  # A hidutil LaunchAgent lacks Input Monitoring, and each run undid the mapping (13/12).
  # nix-darwin's system.keyboard only runs hidutil at activation, lost on reboot.
  targets.darwin.currentHostDefaults.NSGlobalDomain."com.apple.keyboard.modifiermapping.0-0-0" = [
    {
      HIDKeyboardModifierMappingSrc = 30064771129; # Caps Lock
      HIDKeyboardModifierMappingDst = 30064771113; # Escape
    }
  ];

  # Deliberately off PATH: only inf-stg / inf-prod (private trusk checkout's zsh/trusk.zsh) run it.
  # A fixed path, not an env var: HM session vars are skipped by shells that
  # inherit their once-only guard (agent shells).
  home.file.".local/libexec/infisical".source = "${unstablePkgs.infisical}/bin/infisical";

  # Shared clipboard with the other machines (shared/kdeconnect-home.nix).
  nic.kdeconnect = {
    enable = true;
    host = "nbookpro";
  };
}
