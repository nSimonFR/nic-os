# no-renovate: the version is the hermes-agent flake input.
# Hermes Agent (NousResearch/hermes-agent), its lean `messaging` variant — the
# rpi5 Telegram agent run by hosts/rpi5/agents/hermes/hermes.nix.
#
# Built by upstream's own flake (`hermes-agent` input) on its own locked
# nixpkgs, not by a derivation here: the version is that input's tag in
# flake.nix, which Renovate bumps.
{
  hermes-agent,
  stdenv,
}:
hermes-agent.packages.${stdenv.hostPlatform.system}.messaging
