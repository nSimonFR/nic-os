# holographic — Hermes' local fact-store memory provider (SQLite + FTS5). Bundled
# with Hermes until v0.22, which moved it to the plugin catalog.
#
# no-renovate: the pin is the sha Hermes' catalog reviewed
# (plugin-catalog/holographic.yaml at the hermes-agent tag), not the plugin's
# latest. Re-read that file when Renovate bumps hermes-agent.
{ fetchFromGitHub }:
let
  version = "0.54.4";
in
fetchFromGitHub {
  name = "hermes-holographic-${version}-source";
  owner = "itpartypattaya";
  repo = "hermes-plugin-holographic";
  rev = "5afe9278670d5d5419cafdd8cc2a241500e56767";
  hash = "sha256-eDZcZKGiNyN/8MnQ6TjwQYP3E1U0XsXR0650dG/8COs=";
}
