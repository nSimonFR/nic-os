{
  osConfig,
  lib,
  pkgs,
  username,
  ...
}:
let
  # gh through OneCLI (hosts/rpi5/security/onecli.nix), which attaches
  # nSimonFR-ai's token; gh only needs some token to think it is logged in.
  # Except for a real token given by the caller: Ferrum runs gh with the human's,
  # saved in T3's Settings, for its pull request panel.
  ghBrokered = pkgs.writeShellApplication {
    name = "gh";
    text = ''
      proxy=/var/lib/onecli-agent/proxy.env
      if [[ "''${GH_TOKEN-}" =~ ^(gh[a-z]_|github_pat_) ]]; then
        unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
      elif [ -r "$proxy" ]; then
        set -a
        # shellcheck source=/dev/null
        . "$proxy"
        set +a
        export GH_TOKEN=onecli
        unset GITHUB_TOKEN
      fi
      exec ${pkgs.gh}/bin/gh "$@"
    '';
  };
in
{
  imports = [
    ./agents/entire-brain.nix
    ./agents/hermes/hermes.nix
  ];

  # No ~/.ssh/age here: that master key decrypts every secret in the repo,
  # OneCLI's keys included. secrets-zsh (real Linear and Trusk tokens) is not
  # declared on this host at all.
  nic.userSecretsFromSystem = true;
  # Trusk database passwords and MCP tokens: Mac only (home/mcp.nix).
  nic.userSecretsSkip = [ "mcp-secrets" ];

  # The Pi's shared Code Mode server (agents/aperture-codemode.nix) instead of a stdio
  # copy per session (home/mcp.nix): ~60 MiB saved per concurrent Claude session.
  # beast takes plain OpenSSH (Tailscale SSH is off there), authenticated by this
  # host's own key, which beast's authorized_keys lists.
  programs.ssh.settings.beast = {
    HostName = "beast";
    User = "nsimon";
    IdentityFile = "~/.ssh/id_ed25519";
    IdentitiesOnly = true;
  };

  programs.claude-code.mcpServers.aperture = lib.mkForce {
    type = "http";
    url = "http://${lib.head osConfig.services.socketActivate.aperture-codemode.listen}/mcp?client=claude-code";
  };

  home.packages = with pkgs; [
    nodejs_22
    pnpm
    (callPackage ../../pkgs/cli/goplaces.nix { })
    (callPackage ../../pkgs/cli/populartimes.nix { })
    (lib.hiPrio ghBrokered)
  ];

  home = {
    inherit username;
    homeDirectory = "/home/${username}";
  };

}
