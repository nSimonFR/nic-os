# OneCLI (hosts/rpi5/security/onecli.nix) for Claude sessions off the Pi
# (the Mac, beast): opt-in, never a global proxy.
#
# The Pi's proxy reaches less than the Mac does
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
  # This path and AGENT_VAULT_ENV keep the old broker's name: scripts in other repos read them.
  dir = "${config.home.homeDirectory}/.config/agent-vault";
  fetch = import ../shared/onecli-fetch.nix { inherit pkgs tailnetFqdn dir; };
  hook = pkgs.writeShellScript "onecli-env" ''
    [ -n "''${CLAUDE_ENV_FILE:-}" ] || exit 0
    ${fetch}
    [ -r "${dir}/proxy.env" ] && echo "export AGENT_VAULT_ENV=${dir}/proxy.env" >> "$CLAUDE_ENV_FILE"
    exit 0
  '';
in
{
  # SessionStart hook, wired in home/dotfiles/claude-settings.json.
  home.file.".claude/hooks/onecli-env".source = hook;
}
