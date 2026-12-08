# Account 1's OAuth keep-warm: refresh timer + extract to /run/claude-oauth/token,
# read by the gate/Aperture Anthropic pool.
#
# ~/.claude owns the tokens (ADR 0007, update 2026-12-08): the interactive
# sessions refresh it daily, and the old ~/.claude-rc store has been blank since
# 2026-12-03.
{ pkgs, username, ... }:
(import ./claude-oauth-keepwarm.nix { inherit pkgs username; } {
  credentialsFiles = [ "/home/${username}/.claude/.credentials.json" ];
}).nixosConfig
