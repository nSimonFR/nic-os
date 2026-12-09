# Cyrus — Linear coding-agent dispatcher (cyrusagents/cyrus, Apache-2.0).
#
# Receives Linear webhooks, spawns Claude Code (via @anthropic-ai/claude-agent-sdk)
# against issues, opens PRs as the configured GitHub user. Public URL via the 443
# nginx path-mux at /cyrus (front-proxy.nix) → 127.0.0.1:3456 (prefix stripped).
#
# Packaging: source comes from the `cyrus-src` flake input (flake.nix,
# `flake = false`), so it's locked in flake.lock and auto-bumped by
# `nix flake update` (no manual rev/hash to maintain here).
# A one-shot `cyrus-build.service` copies the source into /var/lib/cyrus/src and
# runs `pnpm install --frozen-lockfile && pnpm -r build` on first start (or when
# the pinned rev changes). Pure-Nix packaging via `pnpm.fetchDeps` was tried and
# OOM'd downloading platform-binary deps (win32/musl/etc.) on the rpi5 sandbox.
# The activation approach trades reproducibility for working software — the
# build runs once per source rev, marker file at /var/lib/cyrus/.built-rev
# prevents redundant rebuilds.
#
# Browser use: `enableBrowserUse` (default true) flips upstream's
# CYRUS_BROWSER_USE_ENABLED, which appends a system-prompt addendum telling the
# agent it can drive a real browser. Upstream leaves it off for self-hosts
# because the addendum's two promised binaries are not shipped; we supply them
# (pkgs/agents/agent-browser.nix + pkgs.chromium) and raise MemoryMax to fit a
# headless Chromium in the unit's cgroup.
#
# Aperture path: ANTHROPIC_BASE_URL points at Aperture (ai.gate-mintaka.ts.net).
# Aperture forwards to tiny-llm-gate (127.0.0.1:4001) which injects the rotated
# OAuth token from /run/claude-oauth/token. Aperture logs every request +
# response for observability (/api/sessions). Cyrus's ANTHROPIC_API_KEY is a
# placeholder; tiny-llm-gate replaces the header before hitting Anthropic.
#
# Flip `services.cyrus.enable = true` in configuration.nix AFTER:
#   1. Creating the Linear OAuth app (see manual steps below).
#   2. Encrypting cyrus-linear-{client-id,client-secret,webhook-secret}.age.
#   3. Running `sudo -u cyrus gh auth login` for nSimonFR-ai.
#
# Manual: linear.app → Settings → API → OAuth Applications → New
#   Callback URL:  https://rpi5.gate-mintaka.ts.net/cyrus/callback
#                  (must be exact — cyrus hardcodes /callback, not /oauth/callback;
#                   nginx strips /cyrus so it lands at cyrus's root /callback)
#   Webhook URL:   https://rpi5.gate-mintaka.ts.net/cyrus/linear-webhook
#                  (must be exact — cyrus mounts at /linear-webhook, NOT /webhooks/linear)
#   Scopes:        write, app:assignable, app:mentionable
#   Webhook event: "Agent session events"
{
  config,
  lib,
  pkgs,
  unstablePkgs,
  apertureUrl,
  inputs,
  ...
}:
let
  # Same expression as open-knowledge and the home-manager CLI, so all three
  # share one store path (and one Cachix entry) instead of a second version.
  claudeCode = pkgs.callPackage ../../../pkgs/agents/claude-code.nix {
    inherit (unstablePkgs) claude-code;
  };
  cfg = config.services.cyrus;

  # Source from the `cyrus-src` flake input (flake.nix). Locked in flake.lock
  # and auto-bumped by `nix flake update` (tracks the default branch). `.rev`
  # is the locked commit — used as the cyrus-build rebuild marker so a bump
  # triggers exactly one rebuild.
  cyrusSrc = inputs.cyrus-src;
  cyrusRev = inputs.cyrus-src.rev;

  # ── Browser use ────────────────────────────────────────────────────────────
  # Upstream gates its browser-use system-prompt addendum
  # (packages/edge-worker/src/prompts/browserUsePromptAddendum.ts) behind
  # CYRUS_BROWSER_USE_ENABLED, and the addendum promises the agent two things
  # that cyrus itself does not ship: the `agent-browser` CLI and a Chromium.
  # cyrus-hosted preinstalls both on its cloud droplets; on a self-host we have
  # to provide them, which is what these two derivations are for. Single
  # consumer, so callPackage'd here rather than added to pkgs/overlay.nix.
  agent-browser = pkgs.callPackage ../../../pkgs/agents/agent-browser.nix { };

  # ── `cyrus` CLI wrapper ────────────────────────────────────────────────────
  # This module documents `sudo -u cyrus -H cyrus self-auth-linear` in five
  # places (the header, the `repositories` description, and three runtime "run
  # 'cyrus self-auth-linear' first" hints) — and until now no `cyrus` existed
  # anywhere on the system, so every one of those was an instruction that
  # cannot be followed. `sudo: cyrus: command not found` is the whole
  # bootstrap path, hit twice in one session.
  #
  # There is no upstream bin to install: pnpm never links the workspace CLI's
  # `bin` into a store path we own, and the entry point is a bare
  # /var/lib/cyrus/src/… script that needs node on PATH. So wrap it. The
  # wrapper is what makes the documentation true rather than a rewording of
  # every hint into a 3-line `node …` invocation.
  cyrusCli = pkgs.writeShellApplication {
    name = "cyrus";
    runtimeInputs = [ pkgs.nodejs_22 ];
    text = ''
      APP=/var/lib/cyrus/src/apps/cli/dist/src/app.js
      # -r, not -f: /var/lib/cyrus is 0700, so for any other user the entry
      # point is unreadable rather than absent. Report which of those it is —
      # a flat "not built yet" sends you to inspect a build that is fine.
      if [ ! -r "$APP" ]; then
        if [ "$(id -un)" != "${cfg.user}" ]; then
          echo "cyrus: run this as the ${cfg.user} user:" >&2
          echo "       sudo -u ${cfg.user} -H cyrus $*" >&2
        else
          echo "cyrus: not built yet — $APP is missing." >&2
          echo "       systemctl status cyrus-build.service" >&2
        fi
        exit 1
      fi
      # LINEAR_CLIENT_ID/SECRET and CYRUS_BASE_URL live here, and self-auth-linear
      # cannot do the OAuth exchange without them. Mode 0400 owned by cyrus, so
      # this is readable exactly when running as the cyrus user — which is how
      # every documented invocation is spelled. Pass it only when readable so
      # `cyrus --help` still works for anyone else instead of dying on a
      # permission error.
      if [ -r /run/cyrus/env ]; then
        exec node "$APP" --env-file /run/cyrus/env "$@"
      fi
      echo "cyrus: /run/cyrus/env unreadable — run as the cyrus user" \
           "(sudo -u cyrus -H cyrus ...) for anything needing Linear credentials." >&2
      exec node "$APP" "$@"
    '';
  };

  # ── Repositories cyrus manages ─────────────────────────────────────────────
  # Edit this list to add/remove repos. nic-os is the catch-all: any Linear
  # issue assigned to cyrus without a matching routing label / projectKey /
  # teamKey / [repo=...] description tag lands there instead of triggering
  # cyrus's "Which repository should I work in?" prompt. Other repos match via
  # their name as the routing label. Wired into the repositories option default.
  mkRepo = name: {
    inherit name;
    url = "https://github.com/nSimonFR/${name}.git";
  };
  managedRepos = [
    (mkRepo "nic-os" // { catchAll = true; })
  ]
  ++ map mkRepo [
    "amarre"
    "for-sure"
    "gleaner"
    "sure-nix"
    "terradex"
    "tiny-llm-gate"
  ];
in
{
  options.services.cyrus = {
    enable = lib.mkEnableOption "cyrus — Linear coding-agent dispatcher";

    user = lib.mkOption {
      type = lib.types.str;
      default = "cyrus";
      description = ''
        System user the service runs as. Needs its own $HOME for ~/.cyrus
        (config + state) and ~/.config/gh (for nSimonFR-ai PAT).
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 3456;
      description = "Internal HTTP port. Public URL via the 443 path-mux at /cyrus.";
    };

    baseUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://rpi5.gate-mintaka.ts.net/cyrus";
      description = ''
        Public base URL Linear/GitHub reach. Cyrus is fronted by the 443 nginx
        path-mux at /cyrus (front-proxy.nix, prefix stripped), so its OAuth
        callback + webhook URLs are generated as <baseUrl>/callback,
        <baseUrl>/linear-webhook, <baseUrl>/github-webhook.
      '';
    };

    claudeDefaultModel = lib.mkOption {
      type = lib.types.str;
      default = "opus";
      description = ''
        Top-level `claudeDefaultModel` written to /var/lib/cyrus/.cyrus/config.json
        on each rebuild. Used by edge-worker when neither the session metadata
        nor the repo entry specifies a model. Accepts the same values the CLI
        does — "opus", "sonnet", "haiku", or a full model id like
        "claude-sonnet-4-6".
      '';
    };

    enableUltracode = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Enable ultracode mode for Claude Agent SDK sessions. When true, agents
        operate with expanded token budgets and additional capabilities for
        comprehensive codebase analysis and refactoring tasks. Written into the
        agent's .claude/settings.json by cyrus-rtk-hook.service. Enabled by
        default for this (single-host) deployment.
      '';
    };

    enableBrowserUse = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Give the agent a real browser. Sets `CYRUS_BROWSER_USE_ENABLED=true`,
        which makes cyrus append its browser-use addendum to the session system
        prompt, and puts the two things that addendum promises on the service
        PATH: the `agent-browser` CLI (pkgs/agents/agent-browser.nix) and
        nixpkgs' chromium, wired together via AGENT_BROWSER_EXECUTABLE_PATH.

        Without this the addendum is not injected at all, so leaving it off is
        the honest default upstream picked for self-hosts that lack the
        binaries — here we ship them, so it is on.

        Cost: chromium adds ~400MB to the closure, and a headless Chromium
        lives in cyrus.service's cgroup while a session drives it, which is why
        `memoryMax` is sized for it. On a 4GB rpi5 that is the real constraint;
        flip this off if the box starts thrashing.
      '';
    };

    memoryMax = lib.mkOption {
      type = lib.types.str;
      default = if cfg.enableBrowserUse then "2G" else "768M";
      defaultText = lib.literalExpression ''if enableBrowserUse then "2G" else "768M"'';
      description = ''
        systemd `MemoryMax` for cyrus.service. The agent's Claude process, its
        shell-outs and (with `enableBrowserUse`) a headless Chromium all share
        this cgroup, and Chromium alone sits around 500-700MB across its
        renderer/GPU children — 768M was enough before browser use and is not
        now. A cgroup cap rather than trusting Chromium keeps a runaway session
        from taking the host down with it (see memory: rpi5 OOM thrash).
      '';
    };

    anthropicBaseUrl = lib.mkOption {
      type = lib.types.str;
      default = apertureUrl;
      description = ''
        Where the Claude Agent SDK sends /v1/messages. Default points at
        Aperture (Tailscale-managed proxy with full session observability):
          cyrus → Aperture → tiny-llm-gate → api.anthropic.com
        tiny-llm-gate's Anthropic handler injects the rotated OAuth token
        from /run/claude-oauth/token, so Aperture stays out of credential
        management. See memory: project_claude_code_aperture.md.
      '';
    };

    repositories = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule (
          { config, ... }: {
            options = {
              name = lib.mkOption {
                type = lib.types.str;
                description = "Local repo name.";
              };
              url = lib.mkOption {
                type = lib.types.str;
                description = "HTTPS clone URL; cyrus user uses gh credential helper.";
              };
              workspace = lib.mkOption {
                type = lib.types.str;
                default = "nSimon";
                description = "Linear workspace display name. Must match the workspace OAuth'd via `cyrus self-auth-linear`.";
              };
              routingLabels = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ config.name ];
                defaultText = lib.literalExpression "[ name ]";
                description = ''
                  Linear labels that route issues to this repo. Default is the
                  repo name (matches cyrus `self-add-repo` default).

                  Set to `[]` to make this repo a **catch-all**: any issue with
                  no matching routing label / projectKey / teamKey / `[repo=...]`
                  tag lands here instead of triggering cyrus's "Which repository
                  should I work in?" comment. Only one repo can be catch-all
                  (first one wins in RepositoryRouter).
                '';
              };
              catchAll = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  Convenience flag — sets `routingLabels = []` so cyrus's
                  RepositoryRouter treats this repo as the fallback for issues
                  that don't match any other route.
                '';
              };
            };
          }
        )
      );
      # Defined as `managedRepos` at the top of this file for easy editing.
      default = managedRepos;
      description = ''
        Repositories cyrus manages. Synced declaratively on activation by
        `cyrus-sync-repos.service`:
          - missing repos → `cyrus self-add-repo <url> <workspace> -l <labels>`
          - existing repos → routingLabels reconciled in place via jq

        Bootstrap order (one-time): create Linear OAuth app → encrypt
        cyrus-linear-*.age → `nixos-rebuild switch` → authenticate (below) →
        `nixos-rebuild switch` again (sync-repos picks up the workspace token).

        ⚠ `self-auth-linear` REQUIRES cyrus.service to be stopped. It serves
        the OAuth callback itself, on the same port — and it has to, because
        Linear redirects to <baseUrl>/callback, which the 443 nginx mux maps to
        127.0.0.1:${toString cfg.port}. It therefore cannot pick a free port,
        and against a running cyrus it dies with:

          [ERROR] [CLI] Authentication failed: Server error:
                  listen EADDRINUSE: address already in use 0.0.0.0:${toString cfg.port}

        cyrus is `wantedBy multi-user.target`, so it is always listening by the
        time you reach this step. Run the three together — `;` not `&&`, so
        cyrus comes back even if the browser flow is abandoned:

          sudo systemctl stop cyrus.service; \
            sudo -u ${cfg.user} -H cyrus self-auth-linear; \
            sudo systemctl start cyrus.service

        ⚠ Approve the authorize URL in a browser logged into the **nSimon**
        workspace. The Cyrus OAuth app is PRIVATE to that workspace, and Linear
        resolves a private client_id only within its owner — so approving from
        another workspace you are signed into (Trusk, say) fails with:

          Could not find OAuth client with clientId <id>.
          Please check that you are logged into the correct workspace.

        which reads like a bad/stale client_id and is not. To tell the two
        apart without guessing, query the app with a personal API key: the
        owning workspace's key returns its details, any other workspace's key
        returns "Private application". A genuinely deleted app returns neither.

          query($id:String!){ applicationInfo(clientId:$id){ name developer } }

        The same applies to re-authenticating later. The stored grant expires,
        refresh token included, and every Linear-triggered session then fails
        401/400 before the agent starts — while webhook delivery keeps working,
        so it presents as a routing bug rather than an auth one.
        `sudo -u ${cfg.user} -H cyrus check-tokens` is the one-line diagnosis.

        Removing a repo from the list does NOT remove it from cyrus's
        runtime config — that's a destructive op left to the operator.

        GitHub webhook install: cyrus-sync-github-webhooks.service attempts
        to register a webhook on each github.com repo at
        /github-webhook with the cyrus-github-webhook-secret. nSimonFR-ai
        (the bot account whose PAT cyrus uses) is a collaborator-with-push
        but NOT admin on the nSimonFR org repos, so the GitHub API returns
        404 on /hooks calls. To install a webhook for a new repo, switch
        gh to the owner account and POST it manually:
          gh auth switch --user nSimonFR
          SECRET=$(sudo cat /run/agenix/cyrus-github-webhook-secret)
          jq -nc --arg s "$SECRET" '{name:"web",active:true,events:["issue_comment","pull_request_review","pull_request_review_comment"],config:{url:"https://rpi5.gate-mintaka.ts.net/cyrus/github-webhook",content_type:"json",secret:$s,insecure_ssl:"0"}}' \
            | gh api -X POST /repos/nSimonFR/<repo>/hooks --input -
          gh auth switch --user nSimonFR-ai
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Cyrus's agent clones user repos and runs whatever lint/test/build the
    # repo declares. Many npm packages ship per-platform prebuilt ELFs (biome,
    # esbuild, swc, prisma, sharp, ...) dynamically linked against
    # /lib/ld-linux-aarch64.so.1 + stock glibc. On NixOS those paths don't
    # exist and execve fails before the program starts. nix-ld provides the
    # loader shim at /lib/ld-linux-* and stages a library set under
    # LD_LIBRARY_PATH so generic-Linux binaries Just Work.
    # Makes `sudo -u cyrus -H cyrus <cmd>` — the invocation this module's own
    # docs and runtime hints tell you to run — actually resolve.
    environment.systemPackages = [ cyrusCli ];

    programs.nix-ld = {
      enable = true;
      libraries = with pkgs; [
        stdenv.cc.cc.lib # libstdc++, libgcc_s
        zlib
        openssl
        curl
        glib
        libgcc
      ];
    };

    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.user;
      home = "/var/lib/cyrus";
      createHome = true;
      shell = pkgs.bashInteractive; # needed for `gh auth login` interactive flow
      description = "Cyrus Linear agent";
    };
    users.groups.${cfg.user} = { };

    age.secrets.cyrus-linear-client-id = {
      file = ../secrets/cyrus-linear-client-id.age;
      owner = cfg.user;
      mode = "0400";
    };
    age.secrets.cyrus-linear-client-secret = {
      file = ../secrets/cyrus-linear-client-secret.age;
      owner = cfg.user;
      mode = "0400";
    };
    age.secrets.cyrus-linear-webhook-secret = {
      file = ../secrets/cyrus-linear-webhook-secret.age;
      owner = cfg.user;
      mode = "0400";
    };
    age.secrets.cyrus-github-webhook-secret = {
      file = ../secrets/cyrus-github-webhook-secret.age;
      owner = cfg.user;
      mode = "0400";
    };

    # ── One-shot source build ──────────────────────────────────────────────
    # Copies the pinned Cyrus source to /var/lib/cyrus/src, runs pnpm install
    # + build. Skips work if the marker file matches the pinned rev. Native
    # toolchain (gcc/make/python3) is on PATH for sqlite3 / node-pty.
    systemd.services.cyrus-build = {
      description = "Vendor + build Cyrus source on first run / rev change";
      wantedBy = [ "multi-user.target" ];
      before = [ "cyrus.service" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [
        # CRITICAL: pnpm spawns `sh` to run install-script shell pipelines
        # (e.g. `prebuild-install -r napi || node-gyp rebuild`). Without
        # bash on PATH every child install fails with `spawn sh ENOENT`,
        # surfacing through pnpm as the opaque `exit code -2`.
        pkgs.bash
        pkgs.nodejs_22
        pkgs.pnpm_10
        pkgs.git
        pkgs.gcc
        pkgs.gnumake
        pkgs.python311
        pkgs.coreutils
        pkgs.findutils
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.user;
        Group = cfg.user;
        WorkingDirectory = "/var/lib/cyrus";
        Environment = [
          "HOME=/var/lib/cyrus"
          "PNPM_HOME=/var/lib/cyrus/.pnpm"
          # Cyrus's package.json has a `prepare` lifecycle script that runs
          # husky. We don't want git hooks installed at service-build time
          # (no .git here), and husky's exit code is non-deterministic.
          "HUSKY=0"
        ];
        TimeoutStartSec = "20min";
      };
      script = ''
        set -e
        MARKER=/var/lib/cyrus/.built-rev
        WANT=${cyrusRev}
        # The @anthropic-ai/claude-agent-sdk pulls a per-platform optional dep
        # (`@anthropic-ai/claude-agent-sdk-linux-arm64`) that bundles a generic
        # dynamically-linked claude ELF — unrunnable on NixOS (no /lib64). The
        # SDK has no env override to point at the nixpkgs-patched binary, so we
        # overwrite the bundled file with a symlink to the pinned claude
        # (cyrus's edge-worker doesn't surface pathToClaudeCodeExecutable).
        # Run on the cached path too: a claude-code bump does not change the
        # Cyrus rev, and the old link would dangle once its store path is GC'd.
        # -L catches a link that already dangles.
        link_claude() {
          for bundled in /var/lib/cyrus/src/node_modules/.pnpm/@anthropic-ai+claude-agent-sdk-linux-*/node_modules/@anthropic-ai/claude-agent-sdk-linux-*/claude; do
            if [ -e "$bundled" ] || [ -L "$bundled" ]; then
              ln -sfn ${claudeCode}/bin/claude "$bundled"
              echo "Linked bundled SDK claude to the pinned build: $bundled"
            fi
          done
        }
        if [ -f "$MARKER" ] && [ "$(cat $MARKER)" = "$WANT" ] && [ -f /var/lib/cyrus/src/apps/cli/dist/src/app.js ]; then
          echo "Cyrus already built for rev $WANT — skipping"
          link_claude
          exit 0
        fi
        echo "Building Cyrus rev $WANT"
        rm -rf /var/lib/cyrus/src
        cp -r ${cyrusSrc} /var/lib/cyrus/src
        chmod -R u+w /var/lib/cyrus/src
        cd /var/lib/cyrus/src
        # Strip the workspace-root `prepare` script (husky). Both `pnpm install`
        # and `pnpm rebuild` run it; husky's pnpm-shim spawn fails with exit
        # code -2 in this systemd context (no .git, no interactive TTY), and
        # we don't want git hooks at service-build time anyway.
        ${pkgs.jq}/bin/jq 'del(.scripts.prepare)' package.json > package.json.new \
          && mv package.json.new package.json
        # --child-concurrency=1 is defensive against rpi5 memory pressure:
        # default 5 spawns parallel postinstall scripts that thrash swap.
        pnpm install --frozen-lockfile --child-concurrency=1
        pnpm -r --filter='!@cyrus/electron' --workspace-concurrency=1 build
        link_claude
        echo "$WANT" > $MARKER
        echo "Build complete."
      '';
    };

    # ── Env file generator ─────────────────────────────────────────────────
    systemd.services.cyrus-env = {
      description = "Generate cyrus environment file with secrets";
      wantedBy = [ "multi-user.target" ];
      before = [ "cyrus.service" ];
      after = [ "claude-oauth-extract.service" ];
      wants = [ "claude-oauth-extract.service" ];
      # Reads the GitHub PAT from cyrus's gh CLI keychain — same pattern as
      # forgejo.nix. No agenix entry needed; refresh by re-running
      # `sudo -u cyrus gh auth login`.
      path = [ pkgs.gh ];
      restartTriggers = [
        config.age.secrets.cyrus-linear-client-id.file
        config.age.secrets.cyrus-linear-client-secret.file
        config.age.secrets.cyrus-linear-webhook-secret.file
        config.age.secrets.cyrus-github-webhook-secret.file
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        mkdir -p /run/cyrus
        # gh stores its token under cyrus's HOME; without HOME set, gh looks
        # at /root/.config/gh and errors out with "not logged in".
        GH_TOKEN=$(HOME=/var/lib/cyrus ${pkgs.gh}/bin/gh auth token)
        cat > /run/cyrus/env <<ENVEOF
        LINEAR_CLIENT_ID=$(cat ${config.age.secrets.cyrus-linear-client-id.path})
        LINEAR_CLIENT_SECRET=$(cat ${config.age.secrets.cyrus-linear-client-secret.path})
        LINEAR_WEBHOOK_SECRET=$(cat ${config.age.secrets.cyrus-linear-webhook-secret.path})
        # We self-host the OAuth/webhook endpoint (Tailscale Funnel), so Linear
        # POSTs directly. Without this flag cyrus defaults to "proxy mode" and
        # verifies signatures against CYRUS_API_KEY (the hosted proxy.atcyrus.com
        # path), which we don't use — every webhook would 401.
        LINEAR_DIRECT_WEBHOOKS=true
        CYRUS_BASE_URL=${cfg.baseUrl}
        CYRUS_SERVER_PORT=${toString cfg.port}
        CYRUS_HOME=/var/lib/cyrus/.cyrus
        ANTHROPIC_BASE_URL=${cfg.anthropicBaseUrl}
        ANTHROPIC_API_KEY=injected-by-tiny-llm-gate
        NODE_ENV=production
        # ── GitHub bot identity ──
        # GITHUB_BOT_USERNAME drives two behaviours in EdgeWorker.ts:
        #   1. Filters incoming PR comments to those that @mention the bot.
        #   2. Skips comments authored by the bot itself (loop prevention).
        # When unset, cyrus's tip text defaults to the literal "@cyrusagent"
        # (its hosted SaaS bot, irrelevant here), so the tip becomes a lie.
        GITHUB_BOT_USERNAME=nSimonFR-ai
        GITHUB_TOKEN=$GH_TOKEN
        # CYRUS_HOST_EXTERNAL=true + GITHUB_WEBHOOK_SECRET puts cyrus into
        # "signature verification" mode (verifies X-Hub-Signature-256 against
        # this secret directly). Without these, cyrus expects forwarded
        # webhooks via cyrus's hosted proxy and rejects ours.
        CYRUS_HOST_EXTERNAL=true
        GITHUB_WEBHOOK_SECRET=$(cat ${config.age.secrets.cyrus-github-webhook-secret.path})
        ${lib.optionalString cfg.enableBrowserUse ''
          # ── Browser use ──
          # CYRUS_BROWSER_USE_ENABLED is the only knob cyrus reads; everything
          # below configures the `agent-browser` CLI the addendum tells the agent
          # to call. See RunnerConfigBuilder.ts → appendBrowserUseAddendum().
          CYRUS_BROWSER_USE_ENABLED=true
          # agent-browser's own `install` subcommand fetches a Chrome for Testing
          # build — a generic dynamically-linked ELF that cannot execve on NixOS.
          # Point it at nixpkgs' chromium instead and never run `install`.
          # Note: do NOT also set AGENT_BROWSER_ENGINE=chromium. The engine is a
          # protocol selector, not a browser name, and its only values are
          # `chrome` (CDP, the default) and `lightpanda` — "chromium" is rejected
          # outright and every invocation dies with "Unknown engine". Chromium is
          # a chrome-engine browser; the path below is the whole configuration.
          AGENT_BROWSER_EXECUTABLE_PATH=${pkgs.chromium}/bin/chromium
          # SOCKET_DIR otherwise falls back to XDG_RUNTIME_DIR, which a system
          # user under systemd does not have; the daemon then has nowhere to put
          # its control socket. /tmp is private to the service (PrivateTmp=true)
          # and shares the browser daemon's lifetime, which is what we want.
          AGENT_BROWSER_SOCKET_DIR=/tmp/agent-browser
          # Without this, `agent-browser skills …` dies with "Skills directory not
          # found. Set AGENT_BROWSER_SKILLS_DIR or reinstall via npm" — it looks
          # for the data relative to an npm install prefix we do not have. That
          # matters more than it sounds: the SKILL.md we stage into
          # ~/.claude/skills is only a discovery *stub* whose entire job is to
          # send the agent to `agent-browser skills get core` for the real
          # 516-line usage guide. Unset, the stub is a dead end and the agent
          # falls back to guessing at the CLI.
          AGENT_BROWSER_SKILLS_DIR=${agent-browser}/share/agent-browser/skill-data
          # AGENT_BROWSER_SCREENSHOT_DIR is deliberately NOT set. Its default is
          # $HOME/.agent-browser/tmp/screenshots, which is writable here, and
          # pinning it anywhere else would fight the addendum's own advice to the
          # agent — write screenshots into the workspace so cyrus's attachment
          # upload flow finds them, which the agent does by passing an explicit
          # relative path. An env default cannot express "the current worktree".
          # Chromium's default /dev/shm sizing assumptions do not hold inside a
          # hardened unit — without this the renderer dies on large pages.
          AGENT_BROWSER_ARGS="--disable-dev-shm-usage --disable-gpu"
          # agent-browser leaves its daemon (and the Chromium it owns) resident
          # for an hour of inactivity by default. That is a fine trade on a
          # workstation and a bad one here: ~500MB idling on a 4GB box between
          # Linear issues. Five minutes still covers a single agent session's
          # bursty back-and-forth, and the next command just starts a fresh
          # daemon.
          #
          # It also bounds a sharp edge worth knowing about: the daemon inherits
          # its cwd from whichever invocation first started it, and every
          # *relative* path an agent later passes to `screenshot` resolves
          # against that cwd — not the caller's. In normal operation the first
          # call comes from the agent's worktree, so the addendum's advice to
          # write ./screenshot.png does land in the workspace. But a daemon that
          # outlived the previous session would silently write into the previous
          # worktree, and once that worktree is gone, into a read-only /.
          AGENT_BROWSER_IDLE_TIMEOUT_MS=300000
        ''}
        ENVEOF
        chown ${cfg.user}:${cfg.user} /run/cyrus/env
        chmod 0400 /run/cyrus/env
      '';
    };

    systemd.services.cyrus = {
      description = "Cyrus — Linear coding-agent dispatcher";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network-online.target"
        "cyrus-env.service"
        "cyrus-build.service"
        "tiny-llm-gate.service"
      ];
      wants = [ "network-online.target" ];
      requires = [
        "cyrus-env.service"
        "cyrus-build.service"
      ];
      restartTriggers = [
        config.age.secrets.cyrus-linear-client-id.file
        config.age.secrets.cyrus-linear-client-secret.file
        config.age.secrets.cyrus-linear-webhook-secret.file
        config.age.secrets.cyrus-github-webhook-secret.file
        cfg.claudeDefaultModel
        cfg.enableUltracode
        # Toggling browser use rewrites /run/cyrus/env and the unit's PATH, but
        # cyrus reads CYRUS_BROWSER_USE_ENABLED once at session build time — so
        # without a restart the flip only takes effect at the next crash.
        (lib.boolToString cfg.enableBrowserUse)
      ];
      path = [
        pkgs.git
        pkgs.gh
        pkgs.openssh
        pkgs.nodejs_22
        # Many cyrus-managed repos use pnpm workspaces; agent shells need it
        # on PATH (corepack can't write into the read-only nix-store node).
        pkgs.pnpm_10
        # @anthropic-ai/claude-agent-sdk spawns the `claude` CLI as a child.
        # Without it the SDK exits 127 ("command not found") on every session.
        claudeCode
        # Claude Code's sandbox uses these; missing them only emits warnings
        # (no fatal) but skipping them disables write-isolation.
        pkgs.socat
        pkgs.bubblewrap
        # RTK (Rust Token Killer): the spawned Claude runs `rtk hook claude` as
        # its PreToolUse Bash hook (installed by cyrus-rtk-hook.service), and the
        # rewritten `rtk …` commands execute in the agent's shell — both need
        # rtk on PATH (inherited by the SDK-spawned claude child).
        pkgs.rtk
      ]
      ++ lib.optionals cfg.enableBrowserUse [
        # The browser-use addendum names `agent-browser` as a bare command, so
        # it has to resolve on the agent's shell PATH (inherited from here via
        # the SDK-spawned claude). chromium is reached through
        # AGENT_BROWSER_EXECUTABLE_PATH rather than PATH, but keep it here too
        # so an agent debugging a launch failure can invoke it directly.
        agent-browser
        pkgs.chromium
      ];
      serviceConfig = {
        Type = "simple";
        User = cfg.user;
        Group = cfg.user;
        WorkingDirectory = "/var/lib/cyrus";
        EnvironmentFile = "/run/cyrus/env";
        ExecStart = "${pkgs.nodejs_22}/bin/node /var/lib/cyrus/src/apps/cli/dist/src/app.js start";
        Restart = "on-failure";
        RestartSec = 10;
        MemoryMax = cfg.memoryMax;

        ProtectSystem = "strict";
        ReadWritePaths = [ "/var/lib/cyrus" ];
        # Claude Code uses /tmp/claude-<uid>/ as a working/sandbox dir for
        # Bash tool execution. Without a private writable /tmp under
        # ProtectSystem=strict, every Bash tool call fails with EROFS and
        # the agent reports "read-only filesystem at the harness level".
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        # AF_NETLINK is needed for getifaddrs() — Fastify calls it on listen()
        # to log the bound addresses. Without it Node errors out with
        # `uv_interface_addresses returned Unknown system error 97`
        # (EAFNOSUPPORT) immediately after binding. AF_PACKET would also work
        # via SIOCGIFCONF, but AF_NETLINK is the modern path libuv prefers.
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
          "AF_NETLINK"
        ];
      };
    };

    # ── agent-browser skill ────────────────────────────────────────────────
    # The prompt addendum is a paragraph; the tarball ships the real command
    # reference as a Claude skill. The SDK spawns `claude` with
    # HOME=/var/lib/cyrus, so dropping it in ~/.claude/skills/ makes it a user
    # skill for every session. Symlink (not copy) so a package bump lands
    # without a stale-file step; `L+` replaces whatever is there.
    systemd.tmpfiles.rules = lib.mkIf cfg.enableBrowserUse [
      # Declare .claude explicitly: tmpfiles would otherwise autovivify it as
      # root:root, and cyrus-rtk-hook.service (running as cyrus) could then no
      # longer write settings.json into it.
      "d /var/lib/cyrus/.claude 0755 ${cfg.user} ${cfg.user} -"
      "d /var/lib/cyrus/.claude/skills 0755 ${cfg.user} ${cfg.user} -"
      "L+ /var/lib/cyrus/.claude/skills/agent-browser - - - - ${agent-browser}/share/agent-browser/skills/agent-browser"
    ];

    # ── RTK Claude hook + ultracode install ────────────────────────────────
    # The Claude Agent SDK spawns `claude` with HOME=/var/lib/cyrus, so it reads
    # the user settings at /var/lib/cyrus/.claude/settings.json. Merge in the
    # same PreToolUse → `rtk hook claude` entry used by the interactive Claude
    # config (home/dotfiles/claude-settings.json) so cyrus's agent shell-outs get
    # token-compressed too. Also wire in the ultracode mode setting if enabled.
    # Idempotent: the jq merge replaces .hooks.PreToolUse and .ultracode.
    # NOTE (verify live): whether the SDK honours file-based hooks is unconfirmed
    # — if a session shows no rewriting, fall back to a CLAUDE.md instruction.
    systemd.services.cyrus-rtk-hook = {
      description = "Install the RTK PreToolUse hook and ultracode settings into cyrus's Claude settings";
      wantedBy = [ "multi-user.target" ];
      before = [ "cyrus.service" ];
      path = [
        pkgs.jq
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.user;
        Group = cfg.user;
      };
      script = ''
        set -e
        SETTINGS_DIR=/var/lib/cyrus/.claude
        SETTINGS="$SETTINGS_DIR/settings.json"
        mkdir -p "$SETTINGS_DIR"
        hook='{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"${pkgs.rtk}/bin/rtk hook claude","timeout":10}]}]}'
        ultracode='${if cfg.enableUltracode then "true" else "false"}'
        if [ -f "$SETTINGS" ]; then
          tmp=$(mktemp)
          jq --argjson h "$hook" --argjson u "$ultracode" '.hooks = ((.hooks // {}) * $h) | .ultracode = $u' "$SETTINGS" > "$tmp"
          mv "$tmp" "$SETTINGS"
        else
          echo "{}" | jq --argjson h "$hook" --argjson u "$ultracode" '.hooks = $h | .ultracode = $u' > "$SETTINGS"
        fi
        echo "Installed RTK PreToolUse hook and ultracode=$ultracode into $SETTINGS"
      '';
    };

    # ── Default model sync ─────────────────────────────────────────────────
    # Writes `claudeDefaultModel` to config.json on each rebuild. config.json
    # is the runtime source of truth for the edge-worker; without this step
    # the default ("opus") sticks even after changing the Nix option.
    systemd.services.cyrus-set-model = {
      description = "Sync cyrus claudeDefaultModel into config.json";
      wantedBy = [ "multi-user.target" ];
      after = [ "cyrus-build.service" ];
      requires = [ "cyrus-build.service" ];
      before = [ "cyrus.service" ];
      path = [
        pkgs.jq
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.user;
        Group = cfg.user;
      };
      script = ''
        set -e
        CONFIG=/var/lib/cyrus/.cyrus/config.json
        if [ ! -f "$CONFIG" ]; then
          echo "config.json not present — authenticate first (cyrus.service must be"
          echo "stopped; self-auth-linear needs port ${toString cfg.port} for the OAuth callback):"
          echo "  sudo systemctl stop cyrus.service; sudo -u ${cfg.user} -H cyrus self-auth-linear; sudo systemctl start cyrus.service"
          exit 0
        fi
        tmp=$(mktemp)
        jq --arg m '${cfg.claudeDefaultModel}' '.claudeDefaultModel = $m' "$CONFIG" > "$tmp"
        mv "$tmp" "$CONFIG"
        echo "Set claudeDefaultModel = ${cfg.claudeDefaultModel}"
      '';
    };

    # ── Declarative repo sync ──────────────────────────────────────────────
    # Reads services.cyrus.repositories, ensures each is in config.json by
    # invoking `cyrus self-add-repo` for any missing entry. No-op if Linear
    # OAuth hasn't been bootstrapped yet (linearWorkspaces empty).
    systemd.services.cyrus-sync-repos = lib.mkIf (cfg.repositories != [ ]) {
      description = "Sync declared cyrus repositories with runtime config.json";
      wantedBy = [ "multi-user.target" ];
      after = [
        "cyrus-build.service"
        "cyrus-env.service"
      ];
      requires = [
        "cyrus-build.service"
        "cyrus-env.service"
      ];
      path = [
        pkgs.nodejs_22
        pkgs.git
        pkgs.gh
        pkgs.openssh
        pkgs.jq
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.user;
        Group = cfg.user;
        EnvironmentFile = "/run/cyrus/env";
        Environment = [ "HOME=/var/lib/cyrus" ];
        # Restart cyrus.service iff sync actually mutated config.json. The
        # `+` prefix elevates to root so systemctl works; the script writes a
        # /run flag we check here. Without this, cyrus keeps stale routing
        # labels in memory after a rebuild that changed them.
        ExecStartPost = "+${pkgs.bash}/bin/bash -c '[ -f /var/lib/cyrus/.sync-changed ] && { rm /var/lib/cyrus/.sync-changed; ${pkgs.systemd}/bin/systemctl try-restart cyrus.service; } || true'";
      };
      script =
        let
          normalized = map (r: {
            inherit (r) name url workspace;
            routingLabels = if r.catchAll then [ ] else r.routingLabels;
          }) cfg.repositories;
          reposJson = builtins.toJSON normalized;
        in
        ''
          set -e
          CONFIG=/var/lib/cyrus/.cyrus/config.json
          CHANGED=0
          if [ ! -f "$CONFIG" ]; then
            echo "config.json not present — bootstrap with (cyrus.service must be stopped;"
            echo "self-auth-linear needs port ${toString cfg.port} for the OAuth callback):"
            echo "  sudo systemctl stop cyrus.service; sudo -u ${cfg.user} -H cyrus self-auth-linear; sudo systemctl start cyrus.service"
            exit 0
          fi
          # Skip if no Linear workspace OAuth'd yet (self-add-repo would fail).
          if [ "$(jq '.linearWorkspaces | length' "$CONFIG")" = "0" ]; then
            echo "linearWorkspaces empty — authenticate first (see above); check state with"
            echo "  sudo -u ${cfg.user} -H cyrus check-tokens"
            exit 0
          fi
          declared='${reposJson}'
          existing=$(jq -r '.repositories[].name' "$CONFIG")
          # Process-substitution (not pipe) so CHANGED survives the loop:
          # piped while-loops run in a subshell and lose parent-scope vars.
          while read -r entry; do
            name=$(echo "$entry" | jq -r '.name')
            url=$(echo "$entry" | jq -r '.url')
            workspace=$(echo "$entry" | jq -r '.workspace')
            labels_csv=$(echo "$entry" | jq -r '.routingLabels | join(",")')
            if echo "$existing" | grep -qFx "$name"; then
              # Reconcile routingLabels in place — `self-add-repo` only fires
              # for new entries, so existing repos would otherwise keep their
              # initial label set forever. Idempotent: jq writes only if the
              # array differs.
              current=$(jq -c --arg n "$name" '.repositories[] | select(.name == $n) | (.routingLabels // [])' "$CONFIG")
              want=$(echo "$entry" | jq -c '.routingLabels')
              if [ "$current" != "$want" ]; then
                echo "~ $name routingLabels: $current → $want"
                tmp=$(mktemp)
                jq --arg n "$name" --argjson labels "$want" \
                  '(.repositories[] | select(.name == $n) | .routingLabels) = $labels' \
                  "$CONFIG" > "$tmp" && mv "$tmp" "$CONFIG"
                CHANGED=1
              else
                echo "✓ $name already in config"
              fi
              continue
            fi
            echo "+ adding $name ($url) labels=[$labels_csv]"
            if node /var/lib/cyrus/src/apps/cli/dist/src/app.js \
                --env-file /run/cyrus/env \
                self-add-repo "$url" "$workspace" -l "$labels_csv"; then
              CHANGED=1
            else
              echo "! failed to add $name (continuing)"
            fi
          done < <(echo "$declared" | jq -c '.[]')
          if [ "$CHANGED" = "1" ]; then
            touch /var/lib/cyrus/.sync-changed
            echo "config.json mutated — cyrus will be restarted"
          fi
        '';
    };

    # ── Declarative GitHub webhook sync ───────────────────────────────────
    # For each declared repository whose URL points at github.com, ensure a
    # webhook exists pointing at our /github-webhook endpoint. Idempotent:
    # POSTs a new hook only if no existing one targets the same URL.
    # Uses the GITHUB_TOKEN already in /run/cyrus/env (sourced from gh CLI).
    systemd.services.cyrus-sync-github-webhooks = lib.mkIf (cfg.repositories != [ ]) {
      description = "Sync declared cyrus repositories with GitHub webhooks";
      wantedBy = [ "multi-user.target" ];
      after = [
        "cyrus-env.service"
        "network-online.target"
      ];
      requires = [ "cyrus-env.service" ];
      wants = [ "network-online.target" ];
      path = [
        pkgs.curl
        pkgs.jq
        pkgs.gnused
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.user;
        Group = cfg.user;
        EnvironmentFile = "/run/cyrus/env";
      };
      script =
        let
          reposJson = builtins.toJSON cfg.repositories;
          # cyrus's /github-webhook endpoint
          hookUrl = "${cfg.baseUrl}/github-webhook";
        in
        ''
          set -eu
          declared='${reposJson}'
          echo "$declared" | jq -c '.[]' | while read -r entry; do
            url=$(echo "$entry" | jq -r '.url')
            # Extract owner/repo from github.com URLs only; skip others
            # (forgejo, gitlab, ssh-form, etc. — cyrus doesn't manage those
            # webhooks here).
            slug=$(echo "$url" | sed -nE 's|^https?://github\.com/([^/]+/[^/.]+)(\.git)?/?$|\1|p')
            if [ -z "$slug" ]; then
              echo "↷ skipping non-github URL: $url"
              continue
            fi
            # GitHub returns 404 on /hooks for non-admin tokens (collaborators
            # without admin scope, which is the normal state for nSimonFR-ai:
            # bot account, push but not admin per memory feedback_github_account.md).
            # Webhooks must be created once by the owning nSimonFR account
            # manually — see scripts/install-cyrus-webhooks.sh. Detect that
            # case here and skip silently instead of erroring on each rebuild.
            list_status=$(curl -sS -o /tmp/cyrus-hooks-$$.json -w '%{http_code}' \
              -H "Authorization: Bearer $GITHUB_TOKEN" \
              -H "Accept: application/vnd.github+json" \
              "https://api.github.com/repos/$slug/hooks" || echo "000")
            if [ "$list_status" = "404" ] || [ "$list_status" = "403" ]; then
              echo "↷ $slug: bot lacks admin (HTTP $list_status) — webhook must be installed by repo owner"
              rm -f /tmp/cyrus-hooks-$$.json
              continue
            fi
            if [ "$list_status" != "200" ]; then
              echo "! $slug: unexpected HTTP $list_status listing hooks — skipping"
              rm -f /tmp/cyrus-hooks-$$.json
              continue
            fi
            existing=$(jq -r --arg url "${hookUrl}" '.[] | select(.config.url == $url) | .id' /tmp/cyrus-hooks-$$.json)
            rm -f /tmp/cyrus-hooks-$$.json
            if [ -n "$existing" ]; then
              echo "✓ $slug already has webhook (id $existing)"
              continue
            fi
            echo "+ creating webhook on $slug → ${hookUrl}"
            body=$(jq -nc \
              --arg url "${hookUrl}" \
              --arg secret "$GITHUB_WEBHOOK_SECRET" \
              '{
                name: "web",
                active: true,
                events: ["issue_comment","pull_request_review","pull_request_review_comment"],
                config: { url: $url, content_type: "json", secret: $secret, insecure_ssl: "0" }
              }')
            curl -fsSL -X POST \
              -H "Authorization: Bearer $GITHUB_TOKEN" \
              -H "Accept: application/vnd.github+json" \
              -d "$body" \
              "https://api.github.com/repos/$slug/hooks" >/dev/null \
              && echo "  → ok" \
              || echo "  ! failed to create webhook for $slug (continuing)"
          done
        '';
    };

    # ── Service registration (hosts/rpi5/lib/service-registration.nix) ────────────
    nic.services.cyrus = {
      backup = [ "none" ];
      backupNote =
        "everything under /var/lib/cyrus is rebuildable: src/ + .pnpm are a "
        + "vendored build keyed on .built-rev, .cyrus/config.json is regenerated "
        + "from this module on every rebuild, and ~/.config/gh holds the "
        + "nSimonFR-ai PAT, which is re-obtained by `gh auth login`. Issue state "
        + "lives in Linear.";

      # Fronted by the 443 path-mux at /cyrus, prefix STRIPPED: cyrus mounts
      # /callback, /linear-webhook and /github-webhook at its root and knows its
      # public base only via CYRUS_BASE_URL.
      public = {
        order = 330;
        port = 443;
        backend = "http://127.0.0.1:${toString cfg.port}";
        proxied = true;
        authenticated = true; # webhooks are signature-checked (LINEAR_/GITHUB_WEBHOOK_SECRET)
        muxPath = "/cyrus";
        tile = {
          name = "Cyrus";
          icon = "mdi-robot-outline";
          group = "Dev & AI";
          description = "Linear coding-agent (cyrusagents/cyrus)";
          # No page to open: an API gateway / webhook receiver.
          link = false;
        };
      };
    };
  };
}
