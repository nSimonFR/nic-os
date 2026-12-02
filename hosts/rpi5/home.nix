{
  inputs,
  osConfig,
  lib,
  pkgs,
  username,
  ...
}:
let
  # gh through Agent Vault (hosts/rpi5/security/agent-vault.nix), which attaches
  # nSimonFR-ai's token; gh only needs some token to think it is logged in.
  ghBrokered = pkgs.writeShellApplication {
    name = "gh";
    text = ''
      proxy=/var/lib/agent-vault-hermes/proxy.env
      if [ -r "$proxy" ]; then
        set -a
        # shellcheck source=/dev/null
        . "$proxy"
        set +a
        export GH_TOKEN=agent-vault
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
  # Agent Vault's included. secrets-zsh (real Linear and Trusk tokens) is not
  # declared on this host at all.
  nic.userSecretsFromSystem = true;

  # The Pi's shared Code Mode server (agents/aperture-codemode.nix) instead of a stdio
  # copy per session (home/mcp.nix): ~60 MiB saved per concurrent Claude session.
  # beast takes plain OpenSSH (Tailscale SSH is off there), authenticated by this
  # host's own key, which beast's authorized_keys lists.
  programs.ssh.matchBlocks.beast = {
    hostname = "beast";
    user = "nsimon";
    identityFile = "~/.ssh/id_ed25519";
    identitiesOnly = true;
  };

  programs.claude-code.mcpServers.aperture = lib.mkForce {
    type = "http";
    url = "http://${lib.head osConfig.services.socketActivate.aperture-codemode.listen}/mcp?client=claude-code&send=1";
  };

  home.packages = with pkgs; [
    nodejs_22
    pnpm
    (callPackage ../../pkgs/cli/goplaces.nix { inherit (inputs) goplaces-src; })
    (callPackage ../../pkgs/cli/populartimes.nix { })
    (lib.hiPrio ghBrokered)
  ];

  home = {
    inherit username;
    homeDirectory = "/home/${username}";
  };

}
