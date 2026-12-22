{
  config,
  lib,
  pkgs,
  apertureUrl,
  ...
}:
let
  # Absent where the host skips it (beast: its MCPs all come from Aperture).
  secretsPath = config.nic.userSecrets.mcp-secrets or "/nonexistent";

  # Runs an MCP server with the agenix secrets loaded and uv on PATH. A fixed path,
  # so configs outside this repo (the private trusk checkout's mcp.json) can use it.
  # set -a: the secrets file has bare KEY=value lines, which must reach the child.
  mcpEnv = pkgs.writeShellScript "mcp-env" ''
    set -a
    [ -f "${secretsPath}" ] && . "${secretsPath}"
    set +a
    export PATH=${pkgs.uv}/bin''${PATH:+:$PATH}
    exec "$@"
  '';

  # Aperture's MCP behind Code Mode (search + execute). The send tools are left out, except for
  # Claude Code, which asks Nico before each call to one (T3 approval card, or a dialog in the
  # terminal). The server recognises Claude itself, whatever name its config gives this server.
  # On PATH for clients configured by hand (Codex / ChatGPT Work).
  apertureCodemode = pkgs.writeShellScriptBin "aperture-codemode" ''
    export APERTURE_MCP_URL=${apertureUrl}/v1/mcp
    export CODEMODE_EXCLUDE=${lib.concatStringsSep "," (import ../shared/aperture-send-tools.nix)}
    export CODEMODE_ASK_CLIENTS=claude-code
    exec ${lib.getExe pkgs.aperture-codemode}
  '';

in
{
  # Miro and GitHub come from the claude.ai connectors.
  programs.claude-code.mcpServers = {
    # Every MCP server, aggregated by Aperture (the `connectors` list in
    # hosts/rpi5/agents/aperture-sync.nix); access is by tailnet identity.
    aperture = {
      type = "stdio";
      command = lib.getExe apertureCodemode;
    };
  };

  home.file.".local/libexec/mcp-env".source = mcpEnv;
  home.packages = [ apertureCodemode ];
}
