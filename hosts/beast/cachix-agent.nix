# Cachix Deploy agent — activates the system that .github/workflows/deploy-beast.yml
# built and pushed to nsimon-nicos. BeAsT is usually off or hibernated: a deploy
# queued meanwhile stays Pending and is delivered when the agent reconnects.
#
# Token: one-time, by hand — create the agent "BeAsT" in the nsimon-nicos Deploy
# workspace, then `CACHIX_AGENT_TOKEN=…` in /etc/cachix-agent.token (root, 0600) and
# `systemctl start cachix-agent`. BeAsT has no system-level agenix yet.
{
  config,
  pkgs,
  inputs,
  ...
}:
{
  services.cachix-agent = {
    enable = true;
    package = inputs.cachix.packages.${pkgs.stdenv.hostPlatform.system}.cachix; # see flake.nix
  };

  # Without the token the unit is skipped, not failed: a failed unit would fail the switch.
  systemd.services.cachix-agent.unitConfig.ConditionPathExists =
    config.services.cachix-agent.credentialsFile;
}
