# Cachix Deploy agent — activates the system that .github/workflows/deploy-beast.yml
# queued. BeAsT is usually off: the deployment stays Pending until the agent reconnects.
{ pkgs, inputs, ... }:
{
  age.identityPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  age.secrets.cachix-agent-token.file = ./secrets/cachix-agent-token.age; # CACHIX_AGENT_TOKEN=…

  services.cachix-agent = {
    enable = true;
    package = inputs.cachix.packages.${pkgs.stdenv.hostPlatform.system}.cachix; # see flake.nix
    credentialsFile = "/run/agenix/cachix-agent-token";
  };
}
