{
  description = "nSimon nix config";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11"; # the channel: Hydra-built, so cached

    # `nix fmt` + the `formatting` check (treefmt.nix).
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Left on the branch on purpose. The channel gates on Hydra but not on every
    # aarch64 job, so a rev can land a core package missing from cache.nixos.org
    # (0a3468a4, 2026-09-20: nodejs 26.9.0, ~4h of V8 on the Pi). CI's
    # `build rpi5` job now builds such packages into nsimon-nicos before merge,
    # so bump this freely; a slow PR check is the only cost.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    # Ollama only. The nixpkgs-unstable pin above carries ollama 0.32.4, which
    # refuses to pull qwen3.8:27b (registry answers 412 "requires a newer version
    # of Ollama" — the model landed upstream in 0.32.12). Bumping the shared
    # nixpkgs-unstable to get it would also move the rpi5 (home-assistant,
    # immich, papra, uv) and force a from-source onnxruntime-cuda rebuild for
    # hosts/beast/immich-ml.nix, whose immich must stay in lock-step with the
    # rpi5's — so keep the newer tree scoped to the one package that needs it.
    # Rev is nixpkgs-unstable @ 2026-08-22, ollama 0.32.14.
    nixpkgs-ollama.url = "github:NixOS/nixpkgs/b7b1175dc3ef5ce9057e4e6ba5fc43dc08b5cdc4";

    # Home Assistant only, same reasoning as nixpkgs-ollama above — and the same
    # reason it cannot just ride the shared nixpkgs-unstable pin.
    #
    # HA migrates /var/lib/hass/.storage in place on first start of a newer
    # release and refuses to read it back afterwards ("Storage file http has
    # version 2 which is newer than the max supported version 1"). So the pin
    # feeding it is a one-way ratchet: it may only ever move forward, and a
    # rebuild that moves it backward bricks HA until it is bumped again.
    #
    # That is not hypothetical. On 2026-08-23 a rebuild off a lock-file bump
    # (generation 1088) shipped HA 2026.8.2, which migrated .storage to the new
    # schema; the next rebuild from main (generation 1089, same day) snapped the
    # shared unstable pin back to 2026.7.4 and HA crash-looped for six days —
    # 60k restarts, unnoticed, because the homepage tile kept serving the last
    # cached counts. Scoping HA to its own input means a shared-pin bump can no
    # longer walk it backwards.
    #
    # Rev is nixpkgs-unstable @ 2026-10-20, home-assistant 2026.10.2. Only ever
    # replace this with a rev carrying an equal or newer HA.
    nixpkgs-hass.url = "github:NixOS/nixpkgs/b7b1175dc3ef5ce9057e4e6ba5fc43dc08b5cdc4";

    darwin = {
      url = "github:lnl7/nix-darwin/nix-darwin-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-raspberrypi = {
      url = "github:nvmd/nixos-raspberrypi/main";
      # Do NOT follow nixpkgs: let nixos-raspberrypi use its own pinned nixpkgs
      # so the kernel derivation hash matches what its Cachix cache pre-built
      # (nixos-raspberrypi.cachix.org — see nixConfig below).
    };

    zen-browser = {
      url = "github:0xc000022070/zen-browser-flake";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };

    nix-gaming.url = "github:fufexan/nix-gaming";

    nix-citizen = {
      url = "github:LovingMelody/nix-citizen";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.nix-gaming.follows = "nix-gaming";
    };

    ragenix = {
      url = "github:yaxitech/ragenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Hermes Agent (NousResearch/hermes-agent) — Python+Node AI agent, a full
    # flake carrying its own uv2nix stack (we only pin
    # nixpkgs; forcing the pyproject/uv2nix inputs to follow breaks the build).
    # The rpi5 Telegram agent (succeeded PicoClaw) — see hosts/rpi5/agents/hermes/hermes.nix.
    # We use only the lean `messaging` package variant.
    #
    # ⚠ HELD AT A TAG, on nixpkgs-UNSTABLE. Since v2026.8.3 upstream's
    #   nix/lib.nix asks for `nodejs_26`, which our release nixpkgs does not
    #   carry; following `nixpkgs` there makes the WHOLE rpi5 config fail to
    #   evaluate (hermes.nix puts the package in home.packages):
    #     error: Function called without required argument "nodejs_26" …
    #   Upstream itself builds against nixos-unstable, so Hermes gets its own
    #   unstable package set rather than an alias of an older node major.
    #
    #   Renovate bumps the tag (renovate.json, stable tags only); a nodejs_*
    #   missing from nixpkgs-unstable fails `eval rpi5` on its PR, not main.
    hermes-agent = {
      url = "github:NousResearch/hermes-agent/v0.23.6";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    mac-app-util.url = "github:hraban/mac-app-util";

    nix-flatpak.url = "github:gmodena/nix-flatpak";

    sure-nix = {
      url = "github:nSimonFR/sure-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    for-sure = {
      url = "github:nSimonFR/for-sure?dir=connectors/for-sure";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # AirTrail — self-hosted flight tracker (johanohly/AirTrail), packaged like
    # sure-nix.
    airtrail-nix = {
      url = "github:nSimonFR/airtrail-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Reactive Resume — self-hosted resume builder (rxresu.me), packaged like
    # sure-nix / airtrail-nix. v6 since 6.1.0.
    #
    # pnpmDeps is per-arch and Renovate only fills the x86_64 slot: a version bump
    # needs the aarch64 hash computed BY HAND on aarch64, or it cannot build on the
    # Pi. Since v6 the fetcher comes from reactive-resume-nix's own `nixpkgs-pnpm`
    # input (deliberately not followed here), so the hash no longer depends on
    # this flake's nixpkgs pin.
    reactive-resume-nix = {
      url = "github:nSimonFR/reactive-resume-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Gramps Web genealogy — same pattern as reactive-resume-nix / sure-nix.
    # Rev-pinned: a bump can need new python deps packaged in gramps-web-nix
    # (#438 broke main that way), so Renovate's digest PRs must pass `build rpi5`.
    gramps-web-nix = {
      url = "github:nSimonFR/gramps-web-nix/e26eb767ed7925cfc2c9266899ba4151e5523f52";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Ryot — self-hosted media & life tracker (IgnisDa/ryot), built from source
    # (container-only upstream, not in nixpkgs). Same pattern as the others.
    # Published at github:nSimonFR/ryot-nix (self-hosted Renovate bumps the version;
    # nSimonFR-ai has push access). Bump with `nix flake lock --update-input ryot-nix`.
    # The heavy Rust/Node compile runs in CI (`build rpi5` → nsimon-nicos), not on the Pi.
    ryot-nix = {
      url = "github:nSimonFR/ryot-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # CLIP content filter for Immich Workflows — the sidecar, the WASM plugin and
    # the drainer that used to live in this repo. Extracted so it is installable
    # by anyone (Docker first, Nix second) and testable against a real Immich:
    # 169 unit tests, plus a contract suite that asserts Immich's internal schema
    # and REST routes still match, which is the early warning for an upgrade.
    # Same pattern as sure-nix / airtrail-nix / ryot-nix.
    immich-clip-filter = {
      url = "github:nSimonFR/immich-clip-filter";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Nextcloud MCP server (cbcoutinho), built from its uv.lock by
    # pkgs/agents/nextcloud-mcp.nix: its deps (mcp 2.x, httpx2) run ahead of
    # nixpkgs. Bump: change the tag, then `nix flake lock --update-input nextcloud-mcp-src`.
    nextcloud-mcp-src = {
      url = "github:cbcoutinho/nextcloud-mcp-server/v0.213.1";
      flake = false;
    };
    # Immich MCP server (JoeRu/mcp4immich), same uv.lock build:
    # pkgs/agents/immich-mcp.nix. Bump: change the tag, then
    # `nix flake lock --update-input mcp4immich-src`.
    mcp4immich-src = {
      url = "github:JoeRu/mcp4immich/v1.1.0";
      flake = false;
    };
    pyproject-nix = {
      url = "github:pyproject-nix/pyproject.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    uv2nix = {
      url = "github:pyproject-nix/uv2nix";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    pyproject-build-systems = {
      url = "github:pyproject-nix/build-system-pkgs";
      inputs.pyproject-nix.follows = "pyproject-nix";
      inputs.uv2nix.follows = "uv2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Superlogical's Rex multiplexer (CLI + server; the Mac app is invite-only).
    # Bump: nix flake update rex
    rex = {
      url = "https://pkgs.superlogical.com/rex/nix/snapshot.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # ── Package sources pinned by tag ────────────────────────────────────────
    # `flake = false` inputs read by pkgs/pins.nix: the tag in the URL is the
    # package's version, flake.lock holds the hash. Renovate bumps the tag
    # ("flake input tags" in renovate.json) and relocks in the same commit; by
    # hand: edit the tag, then `nix flake lock`. Recipe: pkgs/README.md.
    blogwatcher-src = {
      url = "github:Hyaxia/blogwatcher/v0.0.4";
      flake = false;
    };
    calino-src = {
      url = "github:Ivan-Malinovski/calino/v0.43.0";
      flake = false;
    };
    # Tags are bare (`2.2.1`). The iOS app 2.2 needs a 2.2 server: older builds
    # 404 its /api/v1/sync-state and log its uploads as `hae_rest`.
    freereps-src = {
      url = "github:meltforce/FreeReps/2.4.0";
      flake = false;
    };
    ha-linky-src = {
      url = "github:bokub/ha-linky/1.9.0";
      flake = false;
    };
    ha-voltalis-src = {
      url = "github:ppaglier/voltalis-homeassistant/0.6.8";
      flake = false;
    };

    # steipete's goplaces CLI (pkgs/cli/goplaces.nix).
    goplaces-src = {
      url = "github:steipete/goplaces/v0.4.3";
      flake = false;
    };

    # Cachix Deploy agent ≥ 1.13.0: 1.11.1/1.12.x run a deployment again each
    # time the server re-sends it (every agent re-register, ~32 s), which re-ran
    # the rpi5 deploy for hours (upstream 37d851cb). Prebuilt on
    # cachix.cachix.org; nixpkgs not followed so the hashes stay cache hits.
    cachix.url = "github:cachix/cachix/v1.13.0";

    # RTK — Rust Token Killer (rtk-ai/rtk), built by pkgs/agents/rtk.nix.
    rtk-src = {
      url = "github:rtk-ai/rtk/v0.51.0";
      flake = false;
    };

    # zoetrope — `zoe`, the TUI that draws a Claude Code / Codex session as a
    # flow graph with its SUBAGENTS nested. Not in nixpkgs, no upstream flake;
    # built by pkgs/cli/zoetrope.nix.
    zoetrope-src = {
      url = "github:furkankly/zoetrope/v0.2.0";
      flake = false;
    };

    # ShowMyCards — self-hosted Magic: The Gathering collection manager
    # (showmycards/showmycards). Source-only input (`flake = false`): the
    # prebuilt image is amd64-only, so pkgs/services/showmycards.nix builds it from source
    # (Go backend + SvelteKit frontend) and exposes `pkgs.showmycards` via an
    # overlay. Bump: change the ref here + `version` in pkgs/services/showmycards.nix, then
    # `sudo nix flake lock --update-input showmycards-src` + rebuild.
    #
    # ⚠ PINNED TO A COMMIT, NOT A TAG. v0.3.0 (2026-05-27) is still upstream's
    #   newest release, but Scryfall retired the plain-JSON bulk downloads in late
    #   July 2026 and v0.3.0 cannot ingest the replacement gzipped-JSONL feed —
    #   every scheduled refresh dies with `unsupported protocol scheme ""`. The
    #   fix (38c0019b, PR #155) landed 21 commits after the tag and has never been
    #   released. Go back to a plain tag pin as soon as upstream cuts one that
    #   contains 38c0019b.
    showmycards-src = {
      url = "github:showmycards/showmycards/b9b322c4acb16466c64c5da6a0be3d6ac6f1601a";
      flake = false;
    };

    # tiny-llm-gate: memory-conscious replacement for LiteLLM.
    # Pinned to a tag; bump the ref to roll forward. Tags must sit on main:
    # v0.9.5/v0.9.6 did not contain v0.9.4's codex provider.
    # v0.9.7 restores the codex provider and adds versioned Anthropic routes.
    # v0.10.2 streams parallel tool-call args sent only in .done (#13).
    # v0.10.3 skipped Codex's additional_tools — left gpt-6-luna with NO tools.
    # v0.10.4 forwards /v1/responses on codex hops unchanged (#15). Test bumps
    # with a prompt that needs shell calls; "say hi" passes with zero tools.
    # v0.10.5 adds the /v0/management usage-hub API (#16); v0.10.6 reports
    # Claude account emails from Anthropic's profile (#17). v0.10.7 lifts the
    # /v1/messages body cap to 32 MiB (#18; memoryMax in tiny-llm-gate.nix follows).
    # v0.10.8 serves the Codex CLI catalog at /codex/models (#19); v0.10.9
    # discovers upstream models at runtime (#20). v0.11.0 adds Jev routers (#21).
    # v0.11.1 retries a ChatGPT stream that answers 200 then goes silent (#22).
    tiny-llm-gate = {
      url = "github:nSimonFR/tiny-llm-gate/v0.11.1";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Cyrus — Linear coding-agent dispatcher (cyrusagents/cyrus). Source-only
    # input (`flake = false`): hosts/rpi5/agents/cyrus.nix vendors it and builds with pnpm
    # at service start. Tracks the default branch (no tag), so `nix flake
    # update` auto-bumps it; cyrus-build.service rebuilds once per rev change.
    # To pin a specific commit/tag instead, append `/<rev-or-tag>` to the URL.
    cyrus-src = {
      url = "github:cyrusagents/cyrus";
      flake = false;
    };

    # linear-t3-relay — Linear Agent Sessions → T3 Code; its home-manager module
    # runs in hosts/nbookpro/linear-t3-relay.nix.
    linear-t3-relay = {
      url = "github:nSimonFR/linear-t3-relay";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # llm-agents.nix: numtide's daily-updated flake of AI coding agent
    # packages. We pull `pi` (pi-coding-agent) from here instead of pinning
    # an upstream tarball ourselves — auto-tracks new releases.
    llm-agents = {
      url = "github:numtide/llm-agents.nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
  };

  nixConfig = {
    extra-substituters = [
      "https://cache.nixos.org"
      # rpi5 kernel/firmware come prebuilt from nixos-raspberrypi's own Cachix.
      # This is the binary cache for the whole rpi5 build — populated upstream via
      # `cachix push` (the nvmd/nixos-raspberrypi repo uses no CI cache service).
      "https://nixos-raspberrypi.cachix.org"
      # Our own: what CI's `build rpi5` job built because nothing else had it.
      "https://nsimon-nicos.cachix.org"
      "https://cachix.cachix.org"
    ];
    extra-trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "nixos-raspberrypi.cachix.org-1:4iMO9LXa8BqhU+Rpg6LQKiGa2lsNh/j2oiYLNOQ5sPI="
      "nsimon-nicos.cachix.org-1:Tu8TcLIpv9Kx+oiyyMkB0Y2KKPYNoc0Ni9E+s/p7LxY="
      "cachix.cachix.org-1:eWNHQldwUO7G2VkjpnjDbWwy4KQ/HNxht7H4SSoMckM="
    ];
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-unstable,
      home-manager,
      darwin,
      ...
    }@inputs:
    let
      inherit (self) outputs;
      username = "nsimon";
      nixconfig = "BeAsT";
      macconfig = "nBookPro";
      rpiconfig = "rpi5";

      # beast's tailnet MagicDNS name — single source of truth for its address.
      # Prefer this over the raw 100.x tailscale IP: it survives a tailnet re-IP
      # and there's exactly one place to change. Resolves from the rpi5 (and the
      # tailnet generally) via MagicDNS.
      beastHost = "beast.gate-mintaka.ts.net";

      # Immich version — SINGLE SOURCE OF TRUTH shared by both hosts. The rpi5
      # runs the Immich *server* from nixpkgs-unstable; beast runs the ML worker
      # (hosts/beast/immich-ml.nix) and Immich REQUIRES server==ML version. Derive it
      # once from the unstable package so the two can never drift: bump nixpkgs-
      # unstable and both hosts move together. (Version is a string attr; reading
      # it forces no build. x86_64 vs aarch64 is irrelevant — same package def.)
      immichVersion =
        (import nixpkgs-unstable {
          system = "x86_64-linux";
          config.allowUnfree = true;
        }).immich.version;

      rpi5Params = {
        tailnetFqdn = "rpi5.gate-mintaka.ts.net";
        inherit beastHost immichVersion;
        beastOllamaUrl = "http://${beastHost}:11434";
        # Tailscale Aperture AI gateway — observability layer in front of tiny-llm-gate.
        # Set to the Aperture hostname after provisioning at aperture.tailscale.com.
        # Until then, points at tiny-llm-gate directly (no-op passthrough).
        apertureUrl = "http://ai.gate-mintaka.ts.net";
        tinyLlmGateUrl = "http://127.0.0.1:4001";
      };
      telegramChatId = 82389391;

      # ── Host facts ────────────────────────────────────────────────────────
      # `hostname` reaches every system AND home-manager config below, but a
      # name alone can't tell a module what a host can *do* — and the two Linux
      # hosts are indistinguishable to `pkgs.stdenv.isDarwin`, which is all a
      # module under home/ used to have to go on. So each row carries a
      # capability set as well. Modules branch on the capability, never on the
      # name, so a fourth host is a row here rather than a new string compare in
      # every module. See docs/adr/0008-host-capabilities-over-hostnames.md.
      hosts = {
        ${nixconfig} = {
          name = nixconfig;
          # Graphical workstation: GUI editors, and the Bitwarden *desktop* app
          # that provides the SSH agent socket home/ssh.nix points at.
          isGraphical = true;
          # Star Citizen launcher config + the two prefix symlinks it writes back
          # through. The Mac is graphical but doesn't run it.
          runsStarCitizen = true;
          # 16K-page kernel — claude-code's vendored ripgrep ships a 4K-page
          # jemalloc and SIGABRTs there. Only the Pi.
          has16KPages = false;
        };
        ${rpiconfig} = {
          name = rpiconfig;
          isGraphical = false;
          runsStarCitizen = false;
          has16KPages = true;
        };
        ${macconfig} = {
          name = macconfig;
          isGraphical = true;
          runsStarCitizen = false;
          has16KPages = false;
        };
      };

      # The argument set every config gets, spelled once instead of seven times.
      # Spelling it out per-site is how `beastHost` came to be referenced by
      # hosts/beast/immich-ml.nix while never being passed to BeAsT — it only survived
      # because the sole reference sits in a `#` comment, where Nix doesn't
      # interpolate. Per-config extras are merged on top at each call site.
      baseArgs = name: {
        inherit
          inputs
          outputs
          username
          telegramChatId
          ;
        hostname = name;
        host = hosts.${name};
      };

      # nixpkgs-unstable for a given system. Four of the five `unstablePkgs`
      # spellings below were byte-identical modulo the system string; the fifth
      # (BeAsT's) needs an overlay and is beastUnstablePkgs below.
      unstableFor =
        system:
        import nixpkgs-unstable {
          inherit system;
          config.allowUnfree = true;
        };

      # Systems we build first-party, pure-Python things for. Deliberately
      # includes x86_64 so the script checks can run on beast (or CI) instead of
      # on the 3.9 GB Pi.
      checkSystems = [
        "aarch64-linux"
        "x86_64-linux"
      ];
      devSystems = checkSystems ++ [ "aarch64-darwin" ];

      # This repo's own packages (pkgs/) as one overlay — single source of truth
      # so `pkgs.rtk`, `pkgs.showmycards` and `pkgs.openrgb-lg`
      # resolve identically in NixOS modules (via hosts/rpi5/overlays.nix and
      # hosts/beast/overlays.nix) and in the standalone home-manager configs below.
      # See pkgs/overlay.nix for what does and does not belong in it.
      nicOsOverlay = import ./pkgs/overlay.nix inputs;

      treefmtFor =
        system: inputs.treefmt-nix.lib.evalModule nixpkgs.legacyPackages.${system} ./treefmt.nix;
    in
    {
      # Exposed so hosts/rpi5/overlays.nix and hosts/beast/overlays.nix pull the same
      # overlay (DRY).
      overlays.nic-os = nicOsOverlay;

      # Run by .github/workflows/nix.yml on every PR. Building nicos-scripts runs
      # its pytest suite (checkPhase), so a broken connector payload fails here
      # instead of at 04:50 on a timer:
      #
      #   nix build .#checks.aarch64-linux.nicos-scripts
      #
      # Prefer that explicit form over bare `nix flake check`, which also forces
      # every other output (the heavy ryot/showmycards/hermes derivations) —
      # expensive on a 3.9 GB Pi.
      checks = nixpkgs.lib.genAttrs checkSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          inherit (nixpkgs) lib;
        in
        {
          inherit (self.packages.${system}) nicos-scripts;
          formatting = (treefmtFor system).config.build.check self;
          # The Claude Code → Aperture shim's session linking (home/claude-aperture-shim/).
          claude-aperture-shim =
            pkgs.runCommand "claude-aperture-shim-tests"
              { nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pytest ])) ]; }
              ''
                cp ${./home/claude-aperture-shim}/session_link.py ${./home/claude-aperture-shim}/test_session_link.py .
                pytest -q -p no:cacheprovider
                touch $out
              '';
          # The Hermes /door plugin (state file and HA resync).
          door-plugin =
            pkgs.runCommand "door-plugin-tests"
              { nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pytest ])) ]; }
              ''
                cp ${./hosts/rpi5/agents/hermes/plugins/door}/__init__.py ${./hosts/rpi5/agents/hermes/plugins/door}/test_door.py .
                pytest -q -p no:cacheprovider
                touch $out
              '';
          # Hermes cron workspaces that ship a unittest suite.
          hermes-workspaces =
            pkgs.runCommand "hermes-workspace-tests" { nativeBuildInputs = [ pkgs.python3 ]; }
              ''
                for d in weekly-events price-watch; do
                  cp -r ${./hosts/rpi5/agents/hermes/workspace}/$d $d
                  chmod -R u+w $d
                  (cd $d && python3 -m unittest discover -s tests -q)
                done
                touch $out
              '';
          # claude-memory-sync.sh (the Home Repo memory hook), against throwaway git repos.
          memory-sync =
            pkgs.runCommand "claude-memory-sync-tests"
              {
                nativeBuildInputs = [
                  pkgs.git
                  pkgs.jq
                  pkgs.hostname
                ];
                src = lib.fileset.toSource {
                  root = ./home/scripts;
                  fileset = lib.fileset.unions [
                    ./home/scripts/claude-memory-sync.sh
                    ./home/scripts/tests/claude-memory-sync.test.sh
                  ];
                };
              }
              ''
                cp -r $src src
                chmod -R u+w src
                patchShebangs src
                bash src/tests/claude-memory-sync.test.sh
                touch $out
              '';
          # worktree-gc.sh (the daily worktree cleanup), against throwaway git repos.
          worktree-gc =
            pkgs.runCommand "worktree-gc-tests"
              {
                nativeBuildInputs = [ pkgs.git ];
                src = lib.fileset.toSource {
                  root = ./home/scripts;
                  fileset = lib.fileset.unions [
                    ./home/scripts/worktree-gc.sh
                    ./home/scripts/tests/worktree-gc.test.sh
                  ];
                };
              }
              ''
                cp -r $src src
                chmod -R u+w src
                patchShebangs src
                bash src/tests/worktree-gc.test.sh
                touch $out
              '';
          # telegram-alert.sh / telegram-send.sh, against a stub curl.
          notify-scripts =
            pkgs.runCommand "notify-script-tests"
              {
                nativeBuildInputs = [ pkgs.jq ];
                src = lib.fileset.toSource {
                  root = ./.;
                  fileset = lib.fileset.unions [
                    ./shared/scripts
                    ./hosts/rpi5/scripts/telegram-alert.sh
                  ];
                };
              }
              ''
                cp -r $src src
                chmod -R u+w src
                patchShebangs src
                bash src/shared/scripts/tests/notify.test.sh
                touch $out
              '';
        }
      );

      formatter = nixpkgs.lib.genAttrs devSystems (system: (treefmtFor system).config.build.wrapper);

      # `nix develop` — python3 + pytest to run the script tests in-tree:
      #   cd hosts/rpi5/scripts/lib && pytest
      # plus shellcheck for the shell scripts under hosts/rpi5/scripts/.
      devShells = nixpkgs.lib.genAttrs devSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = pkgs.mkShellNoCC {
            packages = [
              (pkgs.python3.withPackages (ps: [ ps.pytest ]))
              pkgs.shellcheck
            ];
            shellHook = ''
              echo "nic-os dev shell — script tests: (cd hosts/rpi5/scripts/lib && pytest)"
            '';
          };
        }
      );

      # `nix build .#rtk` — standalone build target to isolate rtk's heavy LTO
      # compile from a full rebuild (build it alone first on the rpi5).
      #
      # `.#reactive-resume` — the EXACT rpi5 Reactive Resume derivation (same
      # nixpkgs + appBasePath as the running system). Exposed as a standalone
      # build target so its ~20-min pnpm/turbo compile can be isolated/pinned.
      # (Was prebuilt by garnix CI — DEPRECATED, garnix shut down 2026-07-15;
      # now built locally, or push to Cachix/attic if a cache is wanted.)
      packages =
        nixpkgs.lib.recursiveUpdate
          (nixpkgs.lib.genAttrs [ "aarch64-linux" "x86_64-linux" "aarch64-darwin" ] (
            system:
            let
              pkgs = import nixpkgs {
                inherit system;
                config.allowUnfree = true;
                overlays = [ nicOsOverlay ];
              };
            in
            {
              inherit (pkgs) rtk;
              # `nix build .#nicos-scripts` — also the flake check (see `checks`).
              inherit (pkgs) nicos-scripts;
              # `nix run .#findmy`: my Find My tags.
              inherit (pkgs) findmy;
              # `nix run .#wifivault`: Wi-Fi passwords <-> Vaultwarden.
              inherit (pkgs) wifivault;
            }
          ))
          {
            aarch64-linux.reactive-resume =
              self.nixosConfigurations.${rpiconfig}.config.services.reactive-resume.package;
            # Expose Ryot as a standalone target (`nix build .#ryot`) so its heavy
            # Rust LTO + Node build can be isolated/pinned and optionally pushed to
            # a binary cache (Cachix/attic). Built locally on the Pi by default —
            # there is no prebuild CI cache (garnix is deprecated). See hosts/rpi5/media/ryot.nix.
            aarch64-linux.ryot = self.nixosConfigurations.${rpiconfig}.config.services.ryot.package;
            # ShowMyCards — `nix build .#showmycards` to isolate its Go (cgo) +
            # SvelteKit compile from a full rebuild and validate/pin it first
            # (no prebuild cache). Pulls the exact rpi5 derivation via the overlay.
            aarch64-linux.showmycards = self.nixosConfigurations.${rpiconfig}.pkgs.showmycards;
            # FreeReps — `nix build .#freereps` to isolate its Go + Vite/React
            # compile from a full rebuild. Same reasoning as showmycards above:
            # no prebuild cache, and this one is OOM-prone on a 4 GB box because
            # the tailscale dependency tree and a Rollup build land in one
            # derivation. See hosts/rpi5/life/freereps.nix.
            aarch64-linux.freereps = self.nixosConfigurations.${rpiconfig}.pkgs.freereps;
            # Hermes Agent — lean `messaging` variant. Exposed as a standalone
            # target (`nix build .#hermes-messaging`) so its heavy uv2nix Python +
            # npm compile can be validated/isolated on the Pi BEFORE wiring the
            # user service (OOM-prone; no prebuild cache). See hosts/rpi5/agents/hermes/hermes.nix.
            aarch64-linux.hermes-messaging = self.nixosConfigurations.${rpiconfig}.pkgs.hermes-messaging;
          };

      nixosConfigurations.${nixconfig} = nixpkgs.lib.nixosSystem rec {
        system = "x86_64-linux";
        specialArgs = baseArgs nixconfig // {
          # beast runs the Immich ML worker; version must match the rpi5 server.
          # `beastHost` is its own tailnet name — referenced by hosts/beast/immich-ml.nix
          # and previously not passed here at all.
          inherit immichVersion beastHost;
          # hosts/beast/t3code.nix reaches the Pi's Agent Vault there.
          inherit (rpi5Params) tailnetFqdn;
        };
        modules = [
          inputs.home-manager.nixosModules.home-manager
          {
            home-manager = {
              useGlobalPkgs = true;
              useUserPackages = true;
              backupFileExtension = "hm-backup";
              extraSpecialArgs = baseArgs nixconfig // {
                inherit (rpi5Params) tailnetFqdn apertureUrl;
                devSetup = false;
                unstablePkgs = unstableFor "x86_64-linux";
              };
              users.${username} = {
                imports = [
                  inputs.ragenix.homeManagerModules.default
                  ./home
                  ./hosts/beast/home.nix
                ];
              };
            };
          }
          ./hosts/beast/configuration.nix
        ];
      };

      nixosConfigurations.${rpiconfig} = inputs.nixos-raspberrypi.lib.nixosSystem {
        # Use our nixpkgs as the base so non-kernel packages hit cache.nixos.org.
        # Kernel/firmware still come from nixos-raspberrypi's overlays (cached on
        # nixos-raspberrypi.cachix.org).
        # This is NOT the same as inputs.nixos-raspberrypi.inputs.nixpkgs.follows (which would
        # break the kernel cache).
        inherit (inputs) nixpkgs;
        specialArgs = baseArgs rpiconfig // {
          inherit (rpi5Params)
            tailnetFqdn
            beastOllamaUrl
            apertureUrl
            tinyLlmGateUrl
            beastHost
            immichVersion
            ;
          inherit (inputs) nixos-raspberrypi;
          unstablePkgs = unstableFor "aarch64-linux";
        };
        modules = [
          ./hosts/rpi5/overlays.nix
          inputs.ragenix.nixosModules.default
          inputs.home-manager.nixosModules.home-manager
          inputs.sure-nix.nixosModules.sure
          inputs.for-sure.nixosModules.default
          inputs.airtrail-nix.nixosModules.airtrail
          inputs.reactive-resume-nix.nixosModules.reactive-resume
          inputs.gramps-web-nix.nixosModules.gramps-web
          inputs.ryot-nix.nixosModules.ryot
          inputs.immich-clip-filter.nixosModules.default
          {
            home-manager = {
              useGlobalPkgs = true;
              useUserPackages = true;
              backupFileExtension = "hm-backup";
              extraSpecialArgs = baseArgs rpiconfig // {
                # tailnetFqdn: home/mcp.nix. apertureUrl + tinyLlmGateUrl:
                # hosts/rpi5/agents/hermes/hermes.nix, which is a home-manager module even
                # though it lives under the host dir (imported via
                # hosts/rpi5/home.nix). beastOllamaUrl has no home-manager consumer
                # and is passed to the system config only.
                inherit (rpi5Params) tailnetFqdn apertureUrl tinyLlmGateUrl;
                devSetup = false;
                unstablePkgs = unstableFor "aarch64-linux";
              };
              users.${username} = {
                imports = [
                  inputs.ragenix.homeManagerModules.default
                  ./home
                  ./hosts/rpi5/home.nix
                ];
              };
            };
          }
          ./hosts/rpi5/configuration.nix
        ];
      };

      darwinConfigurations.${macconfig} = darwin.lib.darwinSystem rec {
        system = "aarch64-darwin";
        specialArgs = baseArgs macconfig;
        modules = [
          ./hosts/nbookpro/configuration.nix
        ];
      };

      homeConfigurations = {
        # No standalone "nsimon@BeAsT": beast's Home Manager is the NixOS module
        # above, switched with the system by system.autoUpgrade. The standalone
        # profile sat unrefreshed from 2026-08-02 to 2026-11-30 (Hyprland 0.52
        # config under a 0.55 system).

        # No standalone "nsimon@rpi5": rpi5's Home Manager is the NixOS module
        # above, activated by deploy-rpi5.yml with the system. A second profile
        # went stale and shadowed it (PATH, user units).

        "${username}@${macconfig}" = home-manager.lib.homeManagerConfiguration {
          pkgs = import nixpkgs {
            system = "aarch64-darwin";
            config.allowUnfree = true;
            overlays = [ nicOsOverlay ];
          };
          extraSpecialArgs = baseArgs macconfig // {
            inherit (rpi5Params) tailnetFqdn apertureUrl;
            devSetup = true;
            unstablePkgs = unstableFor "aarch64-darwin";
          };
          modules = [
            inputs.ragenix.homeManagerModules.default
            ./home
            ./hosts/nbookpro/home.nix
          ];
        };

        # Stock SteamOS; see hosts/steamdeck/README.md.
        "deck@steamdeck" = home-manager.lib.homeManagerConfiguration {
          pkgs = import nixpkgs {
            system = "x86_64-linux";
            # nix-flatpak calls pkgs.flatpak: use SteamOS's own so the user
            # installation stays readable by the Deck's flatpak.
            overlays = [
              nicOsOverlay # pkgs.wifivault
              (final: _: {
                flatpak = final.writeShellScriptBin "flatpak" ''exec /usr/bin/flatpak "$@"'';
              })
            ];
          };
          extraSpecialArgs = {
            inherit (rpi5Params) tailnetFqdn;
            inherit inputs;
          };
          modules = [ ./hosts/steamdeck/home.nix ];
        };
      };

    };
}
