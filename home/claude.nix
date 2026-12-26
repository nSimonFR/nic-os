{
  config,
  pkgs,
  lib,
  unstablePkgs,
  telegramChatId,
  host,
  ...
}:
let
  # Which skills reach which surface (shared/skill-tree.nix defines skill /
  # lineage / surface). shared/skills is auto-discovered, so adding one is still
  # just a directory; Hermes selects the same lineage in hosts/rpi5/agents/hermes/hermes.nix.
  # claude-skills is Claude-Code-only — the Hermes agent already IS the Telegram
  # bot. shared/mtg-skills is in neither, deliberately: MTG surfaces only.
  skillTree = import ../shared/skill-tree.nix { inherit lib; };
  sharedSkillsDir = ../shared/skills;

  # Skills that should ALSO be exposed as Claude Code slash commands
  # (`/pr`, etc.). The SKILL.md frontmatter is benign for
  # Claude Code, which only reads the `description` field.
  claudeSlashCommandSkills = [
    "catch-up"
    "pr"
    "snooze"
    "sol-loop"
    "takeover"
  ];

  skillTargets = [
    ".claude/skills"
    ".codex/skills"
    ".pi/agent/skills"
  ];

  # Trusk lives in the private nSimonFR/trusk checkout (Mac only), never in this
  # public repo. Out-of-store links keep it out of the store too; without the clone
  # they just dangle. Skills are named here because nix cannot read the checkout.
  # The checkout IS ~/MyDocuments/TRUSK (the Trusk repos are its submodules).
  truskDir = "${config.home.homeDirectory}/MyDocuments/TRUSK";
  truskSkills = [
    "demo-tech-slides"
    "designing-schemas-and-migrations"
    "guarded-prod-data-fix"
    "story-review"
    "trusk-data-glossary"
    "trusk-preview-deploy"
    "trusk-ship"
  ];
  truskLink = path: config.lib.file.mkOutOfStoreSymlink "${truskDir}/${path}";

  # AGENTS.md and notes/ need no link: they sit in place at the checkout root, and
  # AGENTS.md loads by walking UP the tree, so it reaches every Trusk repo and nothing
  # else. Never add a CLAUDE.md there: Claude Code skips every AGENTS.md once a
  # CLAUDE.md is on the path, which hid the repos' own.
  truskFiles = lib.optionalAttrs pkgs.stdenv.isDarwin (
    lib.listToAttrs (
      lib.concatMap (
        name:
        map (t: lib.nameValuePair "${t}/${name}" { source = truskLink "skills/${name}"; }) skillTargets
      ) truskSkills
    )
  );

  sharedSkillFiles =
    skillTree.homeFiles {
      targets = skillTargets;
      lineages = [ { source = sharedSkillsDir; } ];
    }
    // skillTree.homeFiles {
      targets = [ ".claude/skills" ];
      lineages = [ { source = ./claude-skills; } ];
    };

  claudeCommandFiles = lib.listToAttrs (
    map (name: {
      name = ".claude/commands/${name}.md";
      value.source =
        let
          shared = sharedSkillsDir + "/${name}";
        in
        (if builtins.pathExists shared then shared else ./claude-skills + "/${name}") + "/SKILL.md";
    }) claudeSlashCommandSkills
  );

  # mcp.json without the URL servers that give no HTTP answer: a tailnet that is
  # switched off would otherwise show as a failed server in every session.
  truskMcpConfig = pkgs.writeShellScript "trusk-mcp-config" ''
    set -u
    jq=${lib.getExe pkgs.jq}
    config=$(< "$1")
    for url in $("$jq" -r '.mcpServers[].url // empty' "$1"); do
      origin=$(printf '%s' "$url" | ${lib.getExe pkgs.gnused} -E 's#^(https?://[^/]+).*#\1/#')
      code=$(${lib.getExe pkgs.curl} -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 3 "$origin")
      if [ "$code" = 000 ]; then
        config=$(printf '%s' "$config" | "$jq" -c --arg url "$url" 'del(.mcpServers[] | select(.url == $url))')
      fi
    done
    printf '%s' "$config"
  '';

  # Batching seam (→ the :8088 aggregator). `source` is null because
  # claude-notify.sh distinguishes "Claude Code" from "Claude PushNotification"
  # per invocation and passes its own.
  agentNotify = (import ../shared/notify.nix { inherit pkgs; }).agent { name = "claude"; };

  # One-shot sender exposed to the `telegram` skill (home/claude-skills/telegram),
  # so the model calls a reviewed script instead of hand-rolling authenticated
  # HTTP with the bot token pasted into a shell command. Not notify.send: the
  # skill targets three different chats, so --chat is per call.
  telegramSend = pkgs.writeShellScriptBin "telegram-send" ''
    export PATH=${
      lib.makeBinPath [
        pkgs.curl
        pkgs.coreutils
      ]
    }''${PATH:+:$PATH}
    export TELEGRAM_CHAT_ID=''${TELEGRAM_CHAT_ID:-${toString telegramChatId}}
    # The script's defaults are Linux paths; home-manager agenix on darwin
    # decrypts under $(getconf DARWIN_USER_TEMP_DIR), a shell expression here.
    export TELEGRAM_TOKEN_FILE="''${TELEGRAM_TOKEN_FILE:-${config.nic.userSecrets.telegram-bot-token}}"
    exec ${pkgs.bash}/bin/bash ${../shared/scripts/telegram-send.sh} "$@"
  '';

  # Two Claude subscriptions, each in its own named config dir; no unnamed default.
  # Each dir is real, with its own `.claude.json` (account profile, org settings,
  # caches); `claudeSharedEntries` link into ~/.claude, so history, skills and
  # settings are shared. T3 keys continuity on the dir's real path, so a thread that
  # switches account goes through T3's context handoff.
  # The login is per account: on macOS each dir path gets its own Keychain slot
  # (`/login` once per dir); on Linux, where the login is a file inside the dir, each
  # account's `claude setup-token` token comes from agenix instead.
  claudeAccounts = [
    "perso"
    "trusk"
  ];
  # Shared between accounts. Anything else Claude Code creates stays per account.
  claudeSharedEntries = [
    "CLAUDE.md"
    "claude-global-prompt.md"
    "claude-local.md"
    "settings.json"
    "settings.local.json"
    "keybindings.json"
    "skills"
    "agents"
    "commands"
    "hooks"
    "plugins"
    "themes"
    "projects"
    "history.jsonl"
    "plans"
    "file-history"
    "todos"
    "jobs"
    "sessions"
    "session-env"
    "shell-snapshots"
  ];
  claudeTokenFile = a: config.nic.userSecrets."claude-token-${a}";
  # Sourced by the wrapper. `perso` unless the caller named a dir. An account dir
  # always gets its own login, never an inherited CLAUDE_CODE_OAUTH_TOKEN, so
  # `claude-trusk` run from a Pro session still bills Trusk. Any other dir
  # (~/.claude, used by rpi5's token refresh) keeps the environment as is.
  claudeAccountEnv = pkgs.writeText "claude-account-env.sh" (
    ''
      export CLAUDE_CONFIG_DIR="''${CLAUDE_CONFIG_DIR:-$HOME/.claude-perso}"
    ''
    + (
      if pkgs.stdenv.isLinux then
        ''
          # A system unit (beast's t3code) has no XDG_RUNTIME_DIR, where home-manager
          # agenix decrypts; the user manager keeps /run/user/<uid> (lingering).
          : "''${XDG_RUNTIME_DIR:=/run/user/$(id -u)}"
          case "$CLAUDE_CONFIG_DIR" in
          ${
            lib.concatMapStrings (a: "  */.claude-${a}) t=${claudeTokenFile a} ;;\n") claudeAccounts
          }  *) t= ;;
          esac
          if [ -n "$t" ]; then
            if [ ! -r "$t" ]; then
              echo "claude: no token at $t for $CLAUDE_CONFIG_DIR" >&2
              exit 1
            fi
            CLAUDE_CODE_OAUTH_TOKEN="$(cat "$t")"
            export CLAUDE_CODE_OAUTH_TOKEN
          fi
        ''
      else
        ''
          # The login is this dir's Keychain slot; an inherited token would override it.
          case "$CLAUDE_CONFIG_DIR" in
          ${
            lib.concatMapStrings (a: "  */.claude-${a}) unset CLAUDE_CODE_OAUTH_TOKEN ;;\n") claudeAccounts
          }esac
        ''
    )
  );
  # `claude-perso` / `claude-trusk`: the same claude, in that account's dir.
  claudeAccountCommands = map (
    a:
    pkgs.writeShellApplication {
      name = "claude-${a}";
      text = ''
        export CLAUDE_CONFIG_DIR="$HOME/.claude-${a}"
        exec "${config.home.profileDirectory}/bin/claude" "$@"
      '';
    }
  ) claudeAccounts;

  # NOTE on ANTHROPIC_BASE_URL (below): the Aperture gate URL is injected here as
  # a wrapper DEFAULT rather than in claude-settings.json's `env` block, where it
  # used to live. A settings-file `env` entry is applied by Claude Code over the
  # process environment, so it could not be overridden by a caller — not by a
  # shell prefix and not even by `--settings`. That silently disabled Remote
  # Control everywhere (it refuses to run unless the session talks to
  # api.anthropic.com) and made claude-local/claude-beast/claude-direct's env
  # prefixes no-ops. `--set-default` keeps identical coverage — every invocation,
  # including the rpi5's headless services and the second config dir, still gets
  # the gate — while letting an explicit `ANTHROPIC_BASE_URL=…` in front of the
  # command win. See home/dotfiles/zsh/aliases.zsh.
  # Built as a list rather than one backslash-continued heredoc so a host-gated
  # flag can be dropped without leaving a dangling continuation behind.
  claudeWrapperFlags =
    # Make this Claude visible to herdr as an agent. herdr matches argv[0]'s
    # basename against its detection manifest (id="claude"), but nix execs as
    # `.claude-wrapped_`, so the pane never registers — agent_status stays
    # "unknown" and it is absent from `herdr agent list`. (The integration hook
    # only reports session identity; state comes from this process match.)
    # HERDR_AGENT names the manifest directly and is the actual fix: cmux skips
    # wrapper scripts it detects and execs deeper, resetting argv[0], but wrapper
    # env still survives. --argv0 is hygiene only — it keeps `ps` readable.
    [
      "--set HERDR_AGENT claude"
      "--argv0 claude"
    ]
    ++ [ "--prefix PATH : /run/wrappers/bin" ]
    # The vendored vendor/ripgrep/arm64-linux/rg in claude-code's npm package
    # ships a jemalloc compiled for 4K pages and SIGABRTs on the rpi5's 16K-page
    # kernel ("<jemalloc>: Unsupported system page size"). Force cli.js onto the
    # system rg. This is a workaround for one host's kernel, so it is applied on
    # that host — BeAsT and the Mac are 4K-page and run the vendored binary
    # upstream ships and tests.
    ++ lib.optionals host.has16KPages [
      "--prefix PATH : ${pkgs.ripgrep}/bin"
      "--set USE_BUILTIN_RIPGREP 0"
    ]
    # The HM wrapper passes `--mcp-config <store json>` as $1 $2; the variadic flag
    # swallows any subcommand after it (`claude auth status` → "config file not
    # found: auth", so T3 Code reports Claude unauthenticated). The `=` form takes
    # exactly one value, and repeated flags still accumulate.
    ++ [
      ''--run 'if [ "$1" = --mcp-config ]; then f=$2; shift 2; set -- "--mcp-config=$f" "$@"; fi' ''
    ]
    # On macOS, 2.1.310's default "system" store fails Aperture's Let's Encrypt
    # chain (UNABLE_TO_GET_ISSUER_CERT_LOCALLY) though curl/openssl/node verify it;
    # hits every direct-to-Aperture caller (T3 Code, desktop app). The shim path
    # is unaffected: NODE_EXTRA_CA_CERTS still adds its CA on top.
    ++ lib.optionals pkgs.stdenv.isDarwin [
      "--set-default CLAUDE_CODE_CERT_STORE bundled"
    ]
    # The Trusk MCP servers come from the private checkout's mcp.json.
    ++ lib.optionals pkgs.stdenv.isDarwin [
      ''--run 'p=${truskDir}/mcp.json; if [ -r "$p" ]; then c=$(${truskMcpConfig} "$p") || c=$p; set -- "--mcp-config=$c" "$@"; fi' ''
    ]
    ++ [ "--run '. ${claudeAccountEnv}'" ]
    ++ [
      ''--set-default ANTHROPIC_BASE_URL "https://ai.gate-mintaka.ts.net"''
      "--set CLAUDE_CODE_PLUGIN_PREFER_HTTPS 1"
      ''--set GIT_SSH_COMMAND "ssh -i ~/.ssh/ai_id_ed25519 -o IdentityAgent=none"''
      ''--set GIT_AUTHOR_NAME "nSimonFR-ai"''
      ''--set GIT_AUTHOR_EMAIL "265587706+nSimonFR-ai@users.noreply.github.com"''
      ''--set GIT_COMMITTER_NAME "nSimonFR-ai"''
      ''--set GIT_COMMITTER_EMAIL "265587706+nSimonFR-ai@users.noreply.github.com"''
      # Not where OneCLI attaches the token instead (hosts/rpi5/home.nix).
      "--run '[ -r /var/lib/onecli-agent/proxy.env ] || export GH_TOKEN=\"$(gh auth token --user nSimonFR-ai 2>/dev/null || true)\"'"
      ''--set GITHUB_TOKEN ""''
    ];

  # Pinned ahead of nixpkgs-unstable so the CLI understands current model IDs,
  # including Haiku. See the package file.
  claudeCodeUpstream = pkgs.callPackage ../pkgs/agents/claude-code.nix {
    inherit (unstablePkgs) claude-code;
  };

  # A thin wrapper beside the upstream binary, not an overrideAttrs of it: that
  # rebuilt the whole 348 MB package under a new hash, so the store and Cachix
  # held it twice (rpi5's open-knowledge uses the unwrapped one).
  claudeCodePkg = pkgs.symlinkJoin {
    inherit (claudeCodeUpstream)
      name
      version
      meta
      passthru
      ;
    paths = [ claudeCodeUpstream ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/claude ${lib.concatStringsSep " " claudeWrapperFlags}
    '';
  };

in
{
  # `telegram-send` on PATH is the executable half of the `telegram` skill below.
  home.packages = [ telegramSend ] ++ claudeAccountCommands;

  # Each account dir is a real dir (an old symlink to ~/.claude is replaced) holding
  # links to `claudeSharedEntries`. Its `.claude.json` is seeded once from ~/.claude's (or
  # ~/.claude.json) without `oauthAccount`, which the next run fetches for that dir's login.
  home.activation.claudeAccountDirs = lib.hm.dag.entryAfter [ "writeBoundary" ] (
    lib.concatMapStrings (a: ''
      d="$HOME/.claude-${a}"
      if [ -L "$d" ]; then run rm "$d"; fi
      run mkdir -p "$d"
      for e in ${lib.escapeShellArgs claudeSharedEntries}; do
        if { [ -e "$HOME/.claude/$e" ] || [ -L "$HOME/.claude/$e" ]; } \
          && [ ! -e "$d/$e" ] && [ ! -L "$d/$e" ]; then
          run ln -s "$HOME/.claude/$e" "$d/$e"
        fi
      done
      src="$HOME/.claude/.claude.json"
      [ -f "$src" ] || src="$HOME/.claude.json"
      if [ ! -e "$d/.claude.json" ] && [ -f "$src" ]; then
        run ${pkgs.bash}/bin/bash -c \
          '${pkgs.jq}/bin/jq "del(.oauthAccount)" "$1" > "$2.new" && chmod 600 "$2.new" && mv "$2.new" "$2"' \
          _ "$src" "$d/.claude.json"
      fi
    '') claudeAccounts
  );

  programs.claude-code = {
    enable = true;
    package = claudeCodePkg;

    # Settings delivered as a writable file via mkOutOfStoreSymlink
    # (points to the repo checkout, not the Nix store) so Claude Code
    # can update them at runtime (e.g. /voice toggle).
    # Baseline: home/dotfiles/claude-settings.json
  };

  # All home-managed files are merged into one set: the skill lineages selected
  # above (shared + Claude-only), Claude slash commands (curated subset), and
  # Claude Code's own settings/hooks. The Hermes agent picks up the same shared
  # lineage via hosts/rpi5/agents/hermes/hermes.nix.
  home.file =
    sharedSkillFiles
    // claudeCommandFiles
    // truskFiles
    // {
      # Writable settings.json — symlinked to the repo checkout so /voice etc.
      # can update it at runtime.
      ".claude/settings.json".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/dotfiles/claude-settings.json";

      # Standing user instructions for every regular Claude Code session.
      ".claude/CLAUDE.md".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/dotfiles/claude-global.md";
      ".claude/claude-global-prompt.md".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/claude-global-prompt.md";
      ".claude-secondary/CLAUDE.md".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/dotfiles/claude-global.md";

      # Second Claude config dir (~/.claude-secondary) — tiny-llm-gate's acct2
      # spare login (see hosts/rpi5/claude/claude-oauth-2.nix). Its settings.json was previously
      # unmanaged; point it at the SAME baseline as ~/.claude so it inherits the
      # Aperture gate URL, permissions and hooks — one source of truth. Writable
      # out-of-store symlink; note runtime toggles (/voice, theme, …) are shared
      # with the primary config since both symlink the same file.
      ".claude-secondary/settings.json".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/dotfiles/claude-settings.json";

      # Keybindings — Enter submits, Shift+Enter inserts a newline. Symlinked to
      # the repo checkout (not the Nix store) so it stays hand-editable.
      # Baseline: home/dotfiles/claude-keybindings.json
      ".claude/keybindings.json".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/dotfiles/claude-keybindings.json";

      # Custom theme, selected by claude-settings.json's `"theme": "custom:nic-dim"`
      # (the `custom:` prefix is literal, and the slug is this FILENAME, not the
      # file's `name` field — so renaming the link breaks the setting).
      #
      # It exists to drag the `inactive` colour down, which is the only lever on the
      # permission-mode row under the input box: that row cannot be hidden, and
      # `default` is the one mode coloured `inactive` rather than yellow/red.
      #
      # Both config dirs get it: settings.json is shared between ~/.claude and
      # ~/.claude-secondary, so the theme setting resolves in both, and a
      # `custom:` slug with no matching file silently falls back to the base theme.
      # Out-of-store symlink so the colour can be retuned with a restart, no rebuild.
      ".claude/themes/nic-dim.json".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/dotfiles/claude-theme.json";
      ".claude-secondary/themes/nic-dim.json".source =
        config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/nic-os/home/dotfiles/claude-theme.json";

      # Unified agent notify gate (see home/scripts/claude-notify.sh). Wired
      # under three hook events in claude-settings.json: UserPromptSubmit
      # (`activity`), Notification (`notification`, idle-gated), and
      # PostToolUse/PushNotification (`push`, always through).
      #
      # The script owns the idle gating only; the payload + POST to the :8088
      # aggregator is the shared seam (shared/notify.nix `agent`), handed over as
      # $AGENT_NOTIFY. This wrapper is the sole entry point, so that variable is
      # always set.
      ".claude/hooks/claude-notify" = {
        source = pkgs.writeShellScript "claude-notify" ''
          export AGENT_NOTIFY=${agentNotify}
          exec ${pkgs.bash}/bin/bash ${./scripts/claude-notify.sh} "$@"
        '';
        executable = true;
      };

      # herdr's agent-state hook: reports agent_session_id + agent_session_path on
      # SessionStart, which is what lets `[session] resume_agents_on_restore` bring
      # a pane back as its conversation instead of a bare shell. Registered in
      # dotfiles/claude-settings.json.
      #
      # Vendored rather than installed by `herdr integration install claude`. That
      # installer writes BOTH the script and a settings registration — and
      # ~/.claude/settings.json is an out-of-store symlink to
      # dotfiles/claude-settings.json, so "registering" means editing a tracked
      # file in this repo. Running it at activation therefore dirtied the working
      # tree on every switch and appended a duplicate SessionStart entry with a
      # host-absolute path. The cost of vendoring is drift: the copy carries
      # HERDR_INTEGRATION_VERSION, so check `herdr integration status
      # --outdated-only` after a herdr bump and re-copy when it complains.
      ".claude/hooks/herdr-agent-state.sh" = {
        source = ./scripts/herdr-agent-state.sh;
        executable = true;
      };

      # SessionStart hook: report `cc` as this pane's display agent, so herdr's
      # agent panel shows the kind inline instead of on a row of its own.
      ".claude/hooks/herdr-agent-code" = {
        source = ./scripts/herdr-agent-code.sh;
        executable = true;
      };

      # Spawned by the status line when the session name changes: /rename becomes
      # the herdr workspace label, unless that label was set by hand.
      ".claude/hooks/herdr-title-sync" = {
        executable = true;
        source = lib.getExe (
          pkgs.writeShellApplication {
            name = "herdr-title-sync";
            runtimeInputs = [
              pkgs.herdr-fork
              pkgs.jq
            ];
            text = builtins.readFile ./scripts/herdr-title-sync.sh;
          }
        );
      };

      # PostToolUse hook on Bash: register each command with atuin under a
      # separate host (ATUIN_HOST_NAME=claude-code) plus a sentinel cwd
      # (~/.claude/bash) so commands sync across devices but stay out of the
      # human's host-/workspace-filtered interactive recall (dotfiles/atuin.toml
      # uses filter_mode = "host" and workspace = true).
      ".claude/hooks/bash-history" = {
        source = ./scripts/claude-bash-history.sh;
        executable = true;
      };

      # SessionStart/Stop hook: sync the shared auto-memory of the Home Repos
      # (~/MyDocuments/PERSO, ~/MyDocuments/TRUSK) between the Mac and the Pi through
      # git — pull before the index loads, commit + push memory/ only after each turn.
      ".claude/hooks/memory-sync" = {
        source = ./scripts/claude-memory-sync.sh;
        executable = true;
      };

      # PostToolUse hook: emit a Wakapi heartbeat for each tool use so Claude
      # Code time-on-task lands in WakaTime stats alongside editor activity.
      ".claude/hooks/wakatime" = {
        source = ./scripts/claude-wakatime.sh;
        executable = true;
      };

      # settings.json `statusLine` — the prompt line under the input box. Styled
      # after the spaceship-prompt zsh theme (home/zsh.nix) so the terminal reads
      # the same whichever side of it you are on; see home/scripts/claude-statusline.sh.
      #
      # Wrapped rather than linked bare (like claude-notify above): Claude Code
      # re-runs this on a 300ms debounce, and a status line that silently degrades
      # because `jq` happened to be missing from the invoking PATH is worse than
      # one that never ships. Pinning jq+git here makes the render hermetic — the
      # script needs nothing else, which is why `rev`/`cut`/`seq` were factored
      # out of it in favour of bash builtins.
      ".claude/hooks/statusline" = {
        executable = true;
        source = pkgs.writeShellScript "claude-statusline" ''
          export PATH=${
            lib.makeBinPath [
              pkgs.jq
              pkgs.git
              pkgs.gawk
            ]
          }''${PATH:+:$PATH}
          exec ${pkgs.bash}/bin/bash ${./scripts/claude-statusline.sh} "$@"
        '';
      };
    };

}
