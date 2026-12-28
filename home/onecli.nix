# OneCLI (hosts/rpi5/security/onecli.nix) for Claude sessions on the Mac and beast: opt-in,
# never a global proxy, because the Pi can't reach every host they can (work tailnet).
# A session only gets AGENT_VAULT_ENV; a skill that needs a brokered key sources it in the
# same command as its call. Exception: beast's T3 server (hosts/beast/t3code.nix).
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
