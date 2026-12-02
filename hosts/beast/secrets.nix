{
  # The host's own SSH key, on the root filesystem. Never the nsimon-age master
  # key: that one opens every host's secrets.
  age.identityPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

  age.secrets.cachix-agent-token.file = ./secrets/cachix-agent-token.age; # CACHIX_AGENT_TOKEN=…
}
