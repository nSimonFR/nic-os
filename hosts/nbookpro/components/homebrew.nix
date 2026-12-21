{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homebrew;
  # Pkg casks whose installer needs sudo, skipped by activation (brew.env).
  skippedCasks = [ "nextcloud" ];
  maxRemovals = 3;
  brewCleanup = pkgs.writeShellApplication {
    name = "brew-cleanup";
    text = builtins.readFile ../scripts/brew-cleanup.sh;
  };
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
      "manaflow-ai/cmux"
      "growlyx/tap"
      "stablyai/orca"
      "getnotchnook/v2"
    ];

    # osxphotos (tap RhetTbull/osxphotos) is off: its 0.78.3 formula has an empty url,
    # which fails `brew bundle` and so every deploy (09/12). Restore both lines once
    # the tap is fixed; nixpkgs marks it broken.
    # omlx is installed by hand: its formula prompts on stdin unless --with-custom-kernel,
    # which needs full Xcode's Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`).
    brews = [
      # Full name: bare `auth0` resolves to homebrew/core and aborts the upgrade.
      "auth0/auth0-cli/auth0"
      "cookcli"
      "helm"
      "growlyx/tap/tailmux"
      "wakeonlan"
    ];

    casks = [
      "bitwarden"
      "chatgpt"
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
      "keybase"
      "keyboardcleantool"
      "ledger-wallet"
      "linear"
      "maccy"
      "macmediakeyforwarder"
      # Client for beast's Sunshine (hosts/beast/sunshine.nix): pair once, then host `beast`.
      "moonlight"
      # rpi5's Nextcloud files in Finder via File Provider (Settings → General →
      # Enable File Provider): no mount, so no "Server connections interrupted".
      "nextcloud"
      # Qualified: the bare `orca` cask is plotly's, not Stably's agent IDE.
      "stablyai/orca/orca"
      "photocraft"
      # lo.cafe's own tap: the homebrew-cask `notchnook` was removed (dead URL).
      "getnotchnook/v2/notchnook-v2"
      "plex"
      "postman"
      "raycast"
      "retroarch-metal" # emerald-trade; same version as the Deck's flatpak for netplay
      "rocket"
      "sikarugir"
      "slack"
      "steam"
      "spotify"
      "telegram"
      # Beta channel: a 3.0 layout is ignored by the stable 2.x app.
      "thaw@beta"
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

  # Replaces onActivation.cleanup: uninstalls what the Brewfile no longer lists, without
  # --zap (zap trashes app data; a hand-installed app vanished with it on the next deploy).
  # More than `maxRemovals` items means a broken Brewfile or an unlisted app, not a
  # cleanup: it removes nothing and says so. Non-fatal: an error here aborted deploys.
  system.activationScripts.homebrew.text = lib.mkAfter ''
    if [ -f "${cfg.prefix}/bin/brew" ]; then
      PATH="${cfg.prefix}/bin:$PATH" \
      sudo --preserve-env=PATH --user=${lib.escapeShellArg cfg.user} --set-home \
        ${lib.getExe brewCleanup} '${pkgs.writeText "Brewfile" cfg.brewfile}' ${toString maxRemovals} \
        || echo "warning: brew cleanup failed; nothing was removed" >&2
    fi
  '';

  # Homebrew 6 refuses to load formulae/casks from non-official taps unless they
  # are trusted (HOMEBREW_REQUIRE_TAP_TRUST). We deliberately use several third-party
  # taps (dbt-labs, jorgelbg, jundot, rhettbull, auth0, sikarugir, …), so the
  # `darwin-rebuild` `brew bundle` step fails on them. Disable the requirement
  # system-wide via Homebrew's env file — read from /etc (which is set up before the
  # bundle runs) on every brew invocation, independent of HOME/XDG.
  # Also skips Mac App Store apps in `brew bundle`: its `mas upgrade` hangs the
  # deploy; macOS updates them itself. Same for pkg casks (skippedCasks): their
  # installer needs sudo, which activation cannot answer (deploy #158).
  # `brew-install-skipped` installs both; they self-update.
  environment.etc."homebrew/brew.env".text = ''
    HOMEBREW_NO_REQUIRE_TAP_TRUST=1
    HOMEBREW_BUNDLE_CASK_SKIP=${lib.concatStringsSep " " skippedCasks}
    HOMEBREW_BUNDLE_MAS_SKIP=${lib.concatMapStringsSep " " toString (lib.attrValues cfg.masApps)}
  '';

  # Run once, in a terminal, on a new Mac (after signing in to the App Store).
  environment.systemPackages = [
    pkgs.mas
    (pkgs.writeShellApplication {
      name = "brew-install-skipped";
      runtimeInputs = [ pkgs.mas ];
      # Both skip what is already installed.
      text = ''
        mas install ${lib.concatMapStringsSep " " toString (lib.attrValues cfg.masApps)} \
          || echo "mas install failed: signed in to the App Store?" >&2
        ${cfg.prefix}/bin/brew install --cask ${lib.concatStringsSep " " skippedCasks}
      '';
    })
  ];
}
