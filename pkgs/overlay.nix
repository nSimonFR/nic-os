# The repo's packages with more than one consumer, as `pkgs.<name>`. One used in a single place
# stays a `pkgs.callPackage` there. Applied by both NixOS hosts' overlays.nix and the
# homeConfigurations in flake.nix.
inputs: final: _prev: {
  # RTK (Rust Token Killer) — built from the rtk-src flake input.
  # Consumers: hosts/rpi5/agents/cyrus.nix, home/, and `nix build .#rtk`.
  rtk = final.callPackage ./agents/rtk.nix { };

  # T3 Code CLI/server. Consumers: hosts/rpi5/agents/t3code.nix (server) and
  # hosts/nbookpro/linear-t3-relay.nix (pairing codes on the Mac).
  t3code = final.callPackage ./agents/t3code.nix { };
  # Its server in Rust. Consumer: shared/t3-server.nix.
  ferrum = final.callPackage ./agents/ferrum { };
  t3code-desktop = final.callPackage ./agents/t3code-desktop.nix { };

  # Code Mode MCP in front of Aperture. Consumers: hosts/rpi5/agents/hermes/hermes.nix
  # and home/mcp.nix (Claude Code, Codex / ChatGPT Work).
  aperture-codemode = final.callPackage ./agents/aperture-codemode { };

  # ShowMyCards (MTG collection manager) — built from the showmycards-src flake
  # input; the prebuilt upstream image is amd64-only.
  # Consumers: hosts/rpi5/life/showmycards.nix and `nix build .#showmycards`.
  showmycards = final.callPackage ./services/showmycards.nix {
    inherit (inputs) showmycards-src;
    # backend/go.mod requires `go 1.26.3` and a pure build can't fetch a
    # toolchain (no network in the sandbox), so pass one that already
    # satisfies it: the default `go` is 1.25.10, too old. go_1_26 is
    # 1.26.4 here, matching upstream's golang:1.26-alpine build image.
    go = final.go_1_26;
  };

  # FreeReps (self-hosted Apple Health server) — built from source; upstream
  # publishes only a docker-compose stack.
  # Consumers: hosts/rpi5/life/freereps.nix (the service) and
  # hosts/rpi5/agents/hermes/hermes.nix (the `-mcp` stdio server), plus
  # `nix build .#freereps`.
  # go.mod wants a newer Go patch than the channel ships (2.7.0: 1.27.5, nixos-26.11 has
  # 1.27.4), and GOTOOLCHAIN=local can't fetch one: take go_1_27 from nixpkgs-unstable.
  freereps = final.callPackage ./services/freereps.nix {
    inherit (inputs.nixpkgs-unstable.legacyPackages.${final.stdenv.hostPlatform.system}) go_1_27;
  };

  # Hermes Agent, `messaging` variant. Consumers: hosts/rpi5/agents/hermes/hermes.nix
  # and `nix build .#hermes-messaging`.
  hermes-messaging = final.callPackage ./agents/hermes-messaging.nix {
    inherit (inputs) hermes-agent;
  };

  # native-mitm: TLS-intercepting proxy. Consumer: hosts/rpi5/network/tailnet-mitm.nix.
  native-mitm = final.callPackage ./services/native-mitm { };

  # nicos-scripts — this repo's own Python: one package holding the shared
  # library plus a console script per unit (bin/homepage-stats, bin/spotify-to-ryot,
  # …), with its pytest suite in checkPhase.
  # Consumers: rpi5 units (paperless, moxfield-sync,
  # travel-cal-sync, homepage, claude-notify-aggregator,
  # ryot connectors), and
  # `nix build .#nicos-scripts` — which is also the flake check.
  nicos-scripts = final.callPackage ./services/nicos-scripts.nix { };
  # The settle retro alone, for hosts that run nothing else of nicos-scripts.
  # Consumers: shared/t3-settle-retro.nix (rpi5, beast) and
  # hosts/nbookpro/t3-settle-retro.nix.
  t3-settle-retro = final.nicos-scripts.slim {
    name = "t3-settle-retro";
    module = "claude.settle_retro";
    files = [
      "claude/__init__.py"
      "claude/settle_retro.py"
      "state.py"
    ];
  };

  # findmy: locate my Find My tags. Consumers: hosts/nbookpro/home.nix (CLI + map)
  # and hosts/rpi5/life/findmy.nix (the map for the iPhone).
  findmy = final.callPackage ./cli/findmy { };

  # Tender: a RomM library in Steam. Consumers: hosts/steamdeck/tender.nix and
  # `nix build .#romm-tender`.
  romm-tender = final.callPackage ./desktop/romm-tender.nix { };

  # wifivault: Wi-Fi passwords <-> the Vaultwarden "Wi-Fi" org. Consumers:
  # hosts/nbookpro/wifivault.nix and hosts/steamdeck/wifivault.nix.
  wifivault = final.callPackage ./cli/wifivault { };

  # KDE Connect for the Mac (KDE's release DMG). Consumer: shared/kdeconnect-home.nix.
  kdeconnect-mac = final.callPackage ./desktop/kdeconnect-mac.nix { };
}
