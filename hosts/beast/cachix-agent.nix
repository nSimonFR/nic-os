# Cachix Deploy agent — activates the system that .github/workflows/deploy-beast.yml
# built and pushed to nsimon-nicos. BeAsT is usually off or hibernated: a deploy
# queued meanwhile stays Pending and is delivered when the agent reconnects.
{ pkgs, inputs, ... }:
{
  services.cachix-agent = {
    enable = true;
    package = inputs.cachix.packages.${pkgs.stdenv.hostPlatform.system}.cachix; # see flake.nix
    credentialsFile = "/run/agenix/cachix-agent-token";
  };
}
