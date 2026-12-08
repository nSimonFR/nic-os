# holographic — Hermes' local fact-store memory provider (SQLite + FTS5). Bundled
# with Hermes until v0.22, which moved it to the plugin catalog.
#
# no-renovate: the pin is the sha Hermes' catalog reviewed
# (plugin-catalog/holographic.yaml at the hermes-agent tag), not the plugin's
# latest. Re-read that file when Renovate bumps hermes-agent.
{ fetchFromGitHub }:
let
  version = "0.33.4";
in
fetchFromGitHub {
  name = "hermes-holographic-${version}-source";
  owner = "itpartypattaya";
  repo = "hermes-plugin-holographic";
  rev = "20ec58ee3e9bb69521650e901327759fe82614bc";
  hash = "sha256-qRM1bekpyGJ2aAvOWnSghzwOqMT/doUprdChUXRMbP0=";
}
