{
  description = "nSimon nix config";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11"; # the channel: Hydra-built, so cached

    # `nix fmt` + the `formatting` check (treefmt.nix).
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Follows the branch. The channel doesn't gate on every aarch64 job, so a rev can miss a core
    # package in cache.nixos.org; CI's `build rpi5` job builds and caches it before merge.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    # Ollama only: newer models need a newer ollama than nixpkgs-unstable, and
    # bumping the shared pin would also move the rpi5 and beast's immich-ml.
    nixpkgs-ollama.url = "github:NixOS/nixpkgs/1c076b3720b7ca036098766d54cd0ca075d88e87";

    # Home Assistant only. HA migrates its .storage in place and cannot read it
    # back with an older release (2026-08-23: six days of crash loop after the
    # shared pin moved backwards). Only ever move this to an equal or newer HA.
    nixpkgs-hass.url = "github:NixOS/nixpkgs/7c3f1a7e463f28ae353c9f19cd3605963f36cb4d";

    # RomM only: its module gained the scan worker on 2026-12-13, after the shared
    # pin, and bumping that one would also move Immich on the rpi5 and beast.
    nixpkgs-romm.url = "github:NixOS/nixpkgs/1e69be93f90631933f1b6cb823bc985c152d2575";

    darwin = {
      url = "github:nix-darwin/nix-darwin/nix-darwin-26.11";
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

    # Hermes Agent, the rpi5 Telegram agent (hosts/rpi5/agents/hermes). Built on
    # its own locked nixpkgs, nothing follows: upstream builds and tests only
    # against its lock, and our nixpkgs-unstable broke it twice (a missing
    # nodejs_*, then patchelf reverted to 0.15.2 under its 0.19 patch, #1471).
    # Its paths come from cache.nixos.org; Renovate bumps the tag.
    hermes-agent.url = "github:NousResearch/hermes-agent/v1.0.8";

    mac-app-util.url = "github:hraban/mac-app-util";

    # Weekly prebuilt nix-index, for `comma` on nBookPro.
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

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

    # Reactive Resume (rxresu.me). pnpmDeps is per-arch and Renovate only fills the x86_64 slot:
    # on a bump, compute the aarch64 hash by hand on aarch64. The fetcher comes from the flake's
    # own `nixpkgs-pnpm` input, not followed here on purpose.
    reactive-resume-nix = {
      url = "github:nSimonFR/reactive-resume-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Gramps Web genealogy — same pattern as reactive-resume-nix / sure-nix.
    # Rev-pinned: a bump can need new python deps packaged in gramps-web-nix
    # (#438 broke main that way), so Renovate's digest PRs must pass `build rpi5`.
    gramps-web-nix = {
      url = "github:nSimonFR/gramps-web-nix/da012c933798daf4eee14a9398bcaaf5b408fa30";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # CLIP album filter and burst stacking for Immich. Its contract tests check Immich's internal schema
    # and routes: look there first when an Immich upgrade breaks it.
    immich-clip-filter = {
      url = "github:nSimonFR/immich-clip-tools";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Nextcloud MCP server (cbcoutinho), built from its uv.lock by
    # pkgs/agents/nextcloud-mcp.nix: its deps (mcp 2.x, httpx2) run ahead of
    # nixpkgs. Bump: change the tag, then `nix flake lock --update-input nextcloud-mcp-src`.
    nextcloud-mcp-src = {
      url = "github:cbcoutinho/nextcloud-mcp-server/v0.278.1";
      flake = false;
    };
    # Immich MCP server (JoeRu/mcp4immich), same uv.lock build:
    # pkgs/agents/immich-mcp.nix. Bump: change the tag, then
    # `nix flake lock --update-input mcp4immich-src`.
    # Paperless MCP server (baruchiro/paperless-mcp, ISC): pkgs/agents/paperless-mcp.nix.
    paperless-mcp-src = {
      url = "github:baruchiro/paperless-mcp/v2.3.1";
      flake = false;
    };
    mcp4immich-src = {
      url = "github:JoeRu/mcp4immich/v1.1.0";
      flake = false;
    };
    # OneCLI's SQL migrations (pkgs/services/onecli/api.nix); same tag as its images.
    onecli-src = {
      url = "github:onecli/onecli/v3.5.0";
      flake = false;
    };
    # woob's site modules (orange, ameli, societegenerale…) for paperless-woob.
    # They are not in the nixpkgs woob package and track portal changes weekly,
    # so this follows master; the daily input bump keeps them fresh.
    woob-src = {
      url = "gitlab:woob/woob";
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
    # Tender (RomM library into Steam). A commit, not a tag: only main runs without
    # Decky; move to the first release after 0.33.1 when it exists.
    romm-tender-src = {
      url = "github:danielcopper/romm-tender/1f2f65d639cc5c9c65f84d064f13a3b3e04ac65c";
      flake = false;
    };
    calino-src = {
      url = "github:Ivan-Malinovski/calino/v0.45.0";
      flake = false;
    };
    # Tags are bare (`2.2.1`). The iOS app 2.2 needs a 2.2 server: older builds
    # 404 its /api/v1/sync-state and log its uploads as `hae_rest`.
    freereps-src = {
      url = "github:meltforce/FreeReps/2.4.4";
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

    # goplaces CLI (pkgs/cli/goplaces.nix).
    goplaces-src = {
      url = "github:openclaw/goplaces/v0.5.4";
      flake = false;
    };

    # Cachix Deploy agent ≥ 1.13.0: 1.11.1/1.12.x run a deployment again each
    # time the server re-sends it (every agent re-register, ~32 s), which re-ran
    # the rpi5 deploy for hours (upstream 37d851cb). Prebuilt on
    # cachix.cachix.org; nixpkgs not followed so the hashes stay cache hits.
    cachix.url = "github:cachix/cachix/v1.15.0";

    # RTK — Rust Token Killer (rtk-ai/rtk), built by pkgs/agents/rtk.nix.
    rtk-src = {
      url = "github:rtk-ai/rtk/v1.4.0";
      flake = false;
    };

    # zoetrope — `zoe`, the TUI that draws a Claude Code / Codex session as a
    # flow graph with its SUBAGENTS nested. Not in nixpkgs, no upstream flake;
    # unused since herdr was removed: drop it with the next lock update.
    zoetrope-src = {
      url = "github:furkankly/zoetrope/v0.2.0";
      flake = false;
    };

    # ShowMyCards (built from source by pkgs/services/showmycards.nix: the image
    # is amd64-only). Pinned to a commit: v0.3.0 cannot read Scryfall's new
    # gzipped-JSONL bulk feed, fixed in 38c0019b (unreleased). Go back to a tag
    # once one contains it.
    showmycards-src = {
      url = "github:showmycards/showmycards/998aa71046dc88676c529de691ca318ab61cd7f3";
      flake = false;
    };

    # tiny-llm-gate: memory-conscious replacement for LiteLLM. Tags must sit on
    # main. Test a bump with a prompt that needs shell calls: "say hi" passes
    # with zero tools.
    tiny-llm-gate = {
      url = "github:nSimonFR/tiny-llm-gate/v0.12.0";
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
      # The work Mac's account name comes from its MDM enrolment, not from setup.
      macUsername = "nicolas.simon";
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

      rpi5Params = rec {
        tailnetFqdn = "rpi5.gate-mintaka.ts.net";
        # The homepage dashboard (hosts/rpi5/network/homepage.nix): its port on
        # the tailnet, and the URL other hosts open (Zen's new tab).
        homepagePort = 8082;
        homepageUrl = "https://${tailnetFqdn}:${toString homepagePort}/";
        inherit beastHost immichVersion;
        beastOllamaUrl = "http://${beastHost}:11434";
        # Tailscale Aperture AI gateway, in front of tiny-llm-gate.
        apertureUrl = "http://ai.gate-mintaka.ts.net";
        tinyLlmGateUrl = "http://127.0.0.1:4001";
      };
      telegramChatId = 82389391;

      # Host facts, reaching every system and home-manager config. Modules branch on a capability,
      # never on the hostname (docs/adr/0008-host-capabilities-over-hostnames.md).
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
          telegramChatId
          ;
        username = if name == macconfig then macUsername else username;
        hostname = name;
        host = hosts.${name};
      };

      # nixpkgs-unstable for a given system.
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
      # so `pkgs.rtk` and `pkgs.showmycards`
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

      # CI (.github/workflows/nix.yml) builds these on every PR; nicos-scripts runs its pytest
      # suite in checkPhase. Locally, build one check (`nix build
      # .#checks.aarch64-linux.nicos-scripts`): `nix flake check` also builds the heavy packages.
      checks = nixpkgs.lib.genAttrs checkSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          inherit (nixpkgs) lib;
        in
        {
          inherit (self.packages.${system}) nicos-scripts native-mitm;
          formatting = (treefmtFor system).config.build.check self;
          # The merge gate's decision logic.
          review-gate =
            pkgs.runCommand "review-gate-tests"
              { nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pytest ])) ]; }
              ''
                cp ${./.github/scripts}/*review_gate.py .
                pytest -q -p no:cacheprovider
                touch $out
              '';
          # The shared T3 policy (shared/t3-policy.nix), as each host renders it: T3
          # refuses to start on an invalid one.
          t3-policy =
            let
              t3 = pkgs.callPackage ./pkgs/agents/t3code.nix { };
              render =
                args:
                pkgs.writeText "t3code-policy.json" (
                  builtins.toJSON (import ./shared/t3-policy.nix ({ inherit lib; } // args))
                );
            in
            pkgs.runCommand "t3-policy-check" { } ''
              export HOME=$TMPDIR
              ${t3}/bin/t3 policy check ${render { }}
              ${t3}/bin/t3 policy check ${
                render {
                  claudeBinary = "/etc/profiles/per-user/nsimon/bin/claude";
                  server = true;
                  home = "/home/nsimon";
                  apertureCodemode = "/etc/profiles/per-user/nsimon/bin/aperture-codemode";
                }
              }
              # BeAsT adds host-only keys (shared/t3-policy-linux.nix).
              ${t3}/bin/t3 policy check ${
                pkgs.writeText "t3code-policy-beast.json"
                  self.nixosConfigurations.BeAsT.config.environment.etc."t3code/policy.json".text
              }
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
          # The Hermes approval hook for the tools that act as Nico.
          send-guard-plugin =
            pkgs.runCommand "send-guard-plugin-tests"
              { nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pytest ])) ]; }
              ''
                cp ${./hosts/rpi5/agents/hermes/plugins/send-guard}/{__init__,test_send_guard}.py .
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
          # claude-mask-secrets.py (the hook that hides secrets from Claude), with the real gitleaks.
          claude-mask-secrets =
            pkgs.runCommand "claude-mask-secrets-tests"
              {
                nativeBuildInputs = [
                  (pkgs.python3.withPackages (ps: [ ps.pytest ]))
                  pkgs.gitleaks
                ];
              }
              ''
                mkdir -p src/tests
                cp ${./home/scripts/claude-mask-secrets.py} src/claude-mask-secrets.py
                cp ${./home/scripts/tests/test_claude_mask_secrets.py} src/tests/test_claude_mask_secrets.py
                export GITLEAKS_MASK_CONFIG=${./home/dotfiles/gitleaks-mask.toml}
                pytest -q -p no:cacheprovider src/tests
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
          # keep-awake.sh (nBookPro), against stub pmset, curl and caffeinate.
          keep-awake =
            pkgs.runCommand "keep-awake-tests"
              {
                src = lib.fileset.toSource {
                  root = ./hosts/nbookpro/scripts;
                  fileset = lib.fileset.unions [
                    ./hosts/nbookpro/scripts/keep-awake.sh
                    ./hosts/nbookpro/scripts/tests/keep-awake.test.sh
                  ];
                };
              }
              ''
                cp -r $src src
                chmod -R u+w src
                patchShebangs src
                bash src/tests/keep-awake.test.sh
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
              # `nix run .#native-mitm.compare` / `.bench`: against the real mitmdump.
              inherit (pkgs) native-mitm;
              # The T3 server in Rust, and the script that starts it.
              inherit (pkgs) ferrum;
              t3-server = import ./shared/t3-server.nix {
                inherit (pkgs) lib;
                inherit pkgs;
              };
              # `nix build .#romm-tender`: the Deck's RomM client (hosts/steamdeck/tender.nix).
              inherit (pkgs) romm-tender;
            }
          ))
          {
            aarch64-linux.reactive-resume =
              self.nixosConfigurations.${rpiconfig}.config.services.reactive-resume.package;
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
          # hosts/beast/t3code.nix reaches the Pi's OneCLI there.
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
                inherit (rpi5Params) tailnetFqdn apertureUrl homepageUrl;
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
            homepagePort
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
        specialArgs = baseArgs macconfig // {
          inherit (rpi5Params) homepageUrl;
        };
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

        "${macUsername}@${macconfig}" = home-manager.lib.homeManagerConfiguration {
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
