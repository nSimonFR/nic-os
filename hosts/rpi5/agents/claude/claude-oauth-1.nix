# Keeps ~/.claude's file login (Pro) fresh and extracts its access token to
# /run/claude-oauth/token, for claude-window-anchor's usage read: the long-lived
# `setup-token` tokens lack the `user:profile` scope /api/oauth/usage needs.
#
# configDir is ~/.claude itself, not an account dir, so the claude wrapper does
# not swap in the long-lived token and `claude auth status` refreshes this login
# (home/claude.nix). ADR 0007: ~/.claude owns the tokens.
{ pkgs, username, ... }:
(import ./claude-oauth-keepwarm.nix { inherit pkgs username; } {
  credentialsFiles = [ "/home/${username}/.claude/.credentials.json" ];
  configDir = "/home/${username}/.claude";
}).nixosConfig
