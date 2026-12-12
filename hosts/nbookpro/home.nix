{
  lib,
  pkgs,
  username,
  unstablePkgs,
  ...
}:
{
  imports = [
    ../../shared/kdeconnect-home.nix
    ./applications-patch.nix
    ./linear-t3-relay.nix
    ./mautrix-imessage.nix
    ./shortcuts-backup.nix
    ./desktop.nix
    ./entire-brain.nix
    ./sudo-agent-forward.nix
    ../../home/agent-vault.nix
    ./rex.nix
    ./beszel-agent.nix
    ./wifivault.nix
    ./symbolic-hotkeys.nix
    ../../shared/t3-keybindings.nix
  ];

  home = {
    inherit username;
    homeDirectory = "/Users/${username}";

    # T3 Code desktop with the Issues page; replaces the manually installed nightly.
    packages = [
      pkgs.t3code-desktop
      pkgs.cinny-desktop # Matrix client for the rpi5 homeserver (:4040)
      pkgs.findmy # my Find My tags (Steam Deck, beast, rpi5)
      (pkgs.writeShellApplication {
        name = "entire-trusk-enable";
        runtimeInputs = [
          (pkgs.callPackage ../../pkgs/cli/entire.nix { })
          pkgs.git
          pkgs.jq
        ];
        text = builtins.readFile ./scripts/entire-trusk-enable.sh;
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

  # Stable path for the Dock's Nextcloud stack: the client's CloudStorage folder name
  # carries the server and account name.
  home.activation.nextcloudLink = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    for d in "$HOME"/Library/CloudStorage/Nextcloud-*; do
      [ -d "$d" ] && run ln -sfn "$d" "$HOME/Nextcloud"
      break
    done
  '';

  # Zen opens a floating URL bar on ⌘T instead of a new tab page; the
  # Preferences policy refuses zen.* prefs, so set it in each profile's user.js.
  home.activation.zenNewTab = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    for d in "$HOME/Library/Application Support/zen/Profiles"/*/; do
      grep -qs 'zen.urlbar.replace-newtab' "$d/user.js" \
        || run sh -c 'echo "user_pref(\"zen.urlbar.replace-newtab\", false);" >> "$1/user.js"' _ "$d"
    done
  '';

  # Deliberately off PATH: only inf-stg / inf-prod (private trusk checkout's zsh/trusk.zsh) run it.
  # A fixed path, not an env var: HM session vars are skipped by shells that
  # inherit their once-only guard (herdr panes, agent shells).
  home.file.".local/libexec/infisical".source = "${unstablePkgs.infisical}/bin/infisical";

  # Shared clipboard with the other machines (shared/kdeconnect-home.nix).
  nic.kdeconnect = {
    enable = true;
    host = "nbookpro";
  };
}
