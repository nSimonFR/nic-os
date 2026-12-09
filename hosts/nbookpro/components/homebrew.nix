{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homebrew;
in
{
  homebrew = {
    enable = true;

    global.brewfile = true;
    caskArgs.language = "en-GB";

    onActivation = {
      autoUpdate = true;
      upgrade = true;
      # Homebrew 7 removed `brew bundle --cleanup`, which nix-darwin 25.11 still passes
      # (fixed on master, 2026-06). The zap runs below instead.
      cleanup = "none";
    };

    taps = [
      "koekeishiya/formulae"
      "dbt-labs/dbt"
      "auth0/auth0-cli"
      "Sikarugir-App/sikarugir"
      "RhetTbull/osxphotos"
      "manaflow-ai/cmux"
      "growlyx/tap"
      "stablyai/orca"
      {
        name = "jundot/omlx";
        clone_target = "https://github.com/jundot/omlx";
      }
    ];

    brews = [
      # Full name: bare `auth0` resolves to homebrew/core and aborts the upgrade.
      "auth0/auth0-cli/auth0"
      "cookcli"
      "helm"
      # Its formula asks on stdin without this flag, which brew bundle cannot answer.
      {
        name = "omlx";
        args = [ "with-custom-kernel" ];
      }
      "RhetTbull/osxphotos/osxphotos"
      "growlyx/tap/tailmux"
      "wakeonlan"
    ];

    casks = [
      "bitwarden"
      "claude"
      "cmux"
      "grok-build-app"
      "cyberduck"
      "docker-desktop"
      "epic-games"
      "ghostty"
      "godot"
      "gramps"
      "iterm2"
      "keyboardcleantool"
      "ledger-wallet"
      "linear"
      "maccy"
      "macmediakeyforwarder"
      # rpi5's Nextcloud files in Finder via File Provider (Settings → General →
      # Enable File Provider): no mount, so no "Server connections interrupted".
      "nextcloud"
      # Qualified: the bare `orca` cask is plotly's, not Stably's agent IDE.
      "stablyai/orca/orca"
      "photocraft"
      "plex"
      "postman"
      "raycast"
      "rocket"
      "sikarugir"
      "slack"
      "steam"
      "t3-code"
      "spotify"
      "telegram"
      "thaw"
      "transmission"
      "warp"
      "webtorrent"
      "whatsapp"
      "zed"
      "zen"
    ];

    masApps = {
      Aware = 1082170746;
      Xcode = 497799835;
      Spark = 6445813049;
      Amphetamine = 937984704;
      TheUnarchiver = 425424353;
    };
  };

  # Replaces onActivation.cleanup = "zap"; same content as nix-darwin's Brewfile,
  # so the same store path. Non-fatal: cleanup errors on a keg whose tap dropped
  # its formula (dbt-postgres), and `set -e` then aborted the whole deploy.
  system.activationScripts.homebrew.text = lib.mkAfter ''
    if [ -f "${cfg.prefix}/bin/brew" ]; then
      PATH="${cfg.prefix}/bin:$PATH" \
      sudo --preserve-env=PATH --user=${lib.escapeShellArg cfg.user} --set-home \
        env HOMEBREW_NO_AUTO_UPDATE=1 \
        brew bundle cleanup --file='${pkgs.writeText "Brewfile" cfg.brewfile}' --force --zap \
        || echo "warning: brew bundle cleanup failed; nothing was removed" >&2
    fi
  '';
}
