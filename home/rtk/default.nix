# RTK for the interactive user: `rtk` on PATH, plus the two agents configured from $HOME.
#   - Pi: a `tool_call` extension that delegates to `rtk rewrite`.
#   - Codex: no command hook, so a global ~/.codex/AGENTS.md asks it to prefix commands.
# Claude Code's hook is in home/dotfiles/claude-settings.json, Cyrus's in its own module.
{ pkgs, ... }:
{
  home.packages = [ pkgs.rtk ];

  home.file.".pi/agent/extensions/rtk.ts".source = ./pi-rtk.ts;

  home.file.".codex/AGENTS.md".source = ./codex-AGENTS.md;
}
