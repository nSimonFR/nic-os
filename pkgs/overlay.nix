# The repo's own packages, exposed as `pkgs.<name>`.
#
# WHAT BELONGS HERE: a package with MORE THAN ONE consumer. An overlay is how a
# derivation gets a single evaluation shared across hosts, NixOS modules and
# standalone home-manager configs — `pkgs.rtk` resolves to the same store path
# everywhere, and `nix build .#rtk` builds exactly what the system runs.
#
# WHAT DOESN'T: a package used in exactly one place. Those stay
# `pkgs.callPackage ./<name>.nix { }` at their single use site — an
# overlay entry would add a name to every host's `pkgs` for no gain. Move one
# here the moment a second consumer appears.
#
# Entries are lazy, so listing a package here costs nothing on a host that
# never references it (openrgb-lg is x86-only, showmycards is built on aarch64).
#
# Applied by hosts/rpi5/overlays.nix, hosts/beast/overlays.nix, and the homeConfigurations
# in flake.nix — all via `outputs.overlays.nic-os`.
inputs: final: _prev: {
  # RTK (Rust Token Killer) — built from the rtk-src flake input.
  # Consumers: hosts/rpi5/agents/cyrus.nix, home/, and `nix build .#rtk`.
  rtk = final.callPackage ./agents/rtk.nix { };

  # T3 Code CLI/server. Consumers: hosts/rpi5/agents/t3code.nix (server) and
  # hosts/nbookpro/linear-t3-relay.nix (pairing codes on the Mac).
  t3code = final.callPackage ./agents/t3code.nix { };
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
  freereps = final.callPackage ./services/freereps.nix { };

  # Hermes Agent, `messaging` variant. Consumers: hosts/rpi5/agents/hermes/hermes.nix
  # and `nix build .#hermes-messaging`.
  hermes-messaging = final.callPackage ./agents/hermes-messaging.nix {
    inherit (inputs) hermes-agent;
  };

  # native-mitm: TLS-intercepting proxy. Consumers: home/claude-aperture-shim.nix
  # (every client) and hosts/rpi5/network/tailnet-mitm.nix.
  native-mitm = final.callPackage ./services/native-mitm { };

  # nicos-scripts — this repo's own Python: one package holding the shared
  # library plus a console script per unit (bin/homepage-stats, bin/spotify-to-ryot,
  # …), with its pytest suite in checkPhase.
  # Consumers: rpi5 units (paperless, moxfield-sync,
  # travel-cal-sync, homepage, claude-notify-aggregator,
  # ryot connectors), and
  # `nix build .#nicos-scripts` — which is also the flake check.
  nicos-scripts = final.callPackage ./services/nicos-scripts.nix { };

  # OpenRGB 1.0rc2 — the first build with working LG monitor support.
  # Consumers: hosts/beast/rgb/openrgb-lg.nix (systemPackages) and
  # hosts/beast/configuration.nix (services.hardware.openrgb.package).
  openrgb-lg = final.callPackage ./rgb/openrgb-lg.nix { };

  # herdr, jerryfane's fork (HerdrUp phone pairing) — replaces nixpkgs' herdr on
  # every host so client and server speak the same protocol.
  # Consumers: home/packages.nix, home/herdr.nix, home/claude.nix (its skill).
  herdr-fork = final.callPackage ./cli/herdr-fork.nix { };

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
