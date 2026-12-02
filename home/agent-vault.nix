# Agent Vault (hosts/rpi5/security/agent-vault.nix) for Claude sessions off the Pi
# (the Mac, beast): opt-in, never a global proxy.
#
# The vault MITMs everything it proxies and the Pi reaches less than the Mac does
# (not the work tailnet), so a session-wide HTTPS_PROXY broke every host the Pi
# can't see, with a misleading x509 (2026-11-03). A session only gets
# AGENT_VAULT_ENV; a skill that needs a brokered key sources it in the same
# command as its call, exactly like on the Pi (shared/skills/ryot).
# (beast's T3 server is the exception: hosts/beast/t3code.nix proxies it whole.)
{
  config,
  pkgs,
  tailnetFqdn,
  ...
}:
let
  dir = "${config.home.homeDirectory}/.config/agent-vault";
  fetch = import ../shared/agent-vault-fetch.nix { inherit pkgs tailnetFqdn dir; };
  hook = pkgs.writeShellScript "agent-vault-env" ''
    [ -n "''${CLAUDE_ENV_FILE:-}" ] || exit 0
    ${fetch}
    [ -r "${dir}/proxy.env" ] && echo "export AGENT_VAULT_ENV=${dir}/proxy.env" >> "$CLAUDE_ENV_FILE"
    exit 0
  '';
in
{
  # SessionStart hook, wired in home/dotfiles/claude-settings.json.
  home.file.".claude/hooks/agent-vault-env".source = hook;
}
