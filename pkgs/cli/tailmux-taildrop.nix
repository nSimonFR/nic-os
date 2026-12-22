# no-renovate: temporary, until a tailmux release ships Taildrop.
# tailmux with Taildrop (GrowlyX/tailmux#94, from the nSimonFR-ai fork): the
# release build answers 404 to every file transfer. The Mac's daemon runs this
# (hosts/nbookpro/configuration.nix); the Homebrew formula stays for TailmuxBar
# and `brew upgrade`. Once a release includes #94, drop this file and point the
# daemon back at /opt/homebrew/opt/tailmux/bin/tailmux.
{
  lib,
  buildGoModule,
  fetchFromGitHub,
}:
let
  rev = "f07d4e060114118dea3b335cb8e4d09230e0efef";
in
buildGoModule {
  pname = "tailmux";
  version = "2.1.3-taildrop-${builtins.substring 0 7 rev}";

  src = fetchFromGitHub {
    owner = "nSimonFR-ai";
    repo = "tailmux";
    inherit rev;
    hash = "sha256-UhberkOpc0gUO4DLsMKPv9WfQPVphf/EYKMfrctHEb0=";
  };
  vendorHash = "sha256-+sdZm32vjrJnA3Eh2BXud02NPU7BqSTkpevxyjpTeP8=";

  subPackages = [ "cmd/tailmux" ];
  env.CGO_ENABLED = "0";
  # Same paths as the Homebrew formula, so this build finds the same node state.
  ldflags = [
    "-s"
    "-w"
    "-X main.version=2.1.3-taildrop"
    "-X main.defaultConfig=/opt/homebrew/etc/tailmux/config.json"
    "-X github.com/GrowlyX/tailmux/internal/mux.DefaultStateDir=/opt/homebrew/var/lib/tailmux"
  ];
  # The tests start lab tailnets: no network in the sandbox.
  doCheck = false;

  meta = {
    description = "Several tailnets at once on one machine, with Taildrop";
    homepage = "https://github.com/GrowlyX/tailmux/pull/94";
    license = lib.licenses.bsd3;
    mainProgram = "tailmux";
  };
}
