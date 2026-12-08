# A source pinned as a `flake = false` input in flake.nix, read from flake.lock.
#
#   pin = import ../pins.nix "calino-src";
#   version = pin.version;  # "0.43.0" from the tag `v0.43.0` in the input URL
#   src = pin.src;          # the locked tree, verified against its narHash
#
# The version lives once, in the input URL (`github:OWNER/REPO/<tag>`), where
# Renovate bumps it (renovate.json, "flake input tags") and `nix flake lock`
# relocks it. No `hash` beside the package and no mirrored `version` to keep in
# step: rtk was labelled 1.3.0 for weeks while its input still built v0.51.0.
#
# Read from the lock, not from `inputs`, so a file stays `callPackage <file> { }`
# — what scripts/nix-fix-hashes.py builds to recompute a dependency hash
# (vendorHash, npmDepsHash, pnpmDeps) after a bump. `fetchTree` on a locked node
# is pure and resolves to the same store path as the flake input itself.
#
# An input on a branch or bare rev (no tag) gets `0-unstable-<short rev>`.
name:
let
  lock = builtins.fromJSON (builtins.readFile ../flake.lock);
  node = lock.nodes.${lock.nodes.root.inputs.${name}};
  ref = node.original.ref or "";
  isTag = builtins.match "v?[0-9]+\\..*" ref != null;
  bare =
    if builtins.substring 0 1 ref == "v" then
      builtins.substring 1 (builtins.stringLength ref) ref
    else
      ref;
in
{
  src = builtins.fetchTree node.locked;
  version = if isTag then bare else "0-unstable-${builtins.substring 0 7 node.locked.rev}";
  inherit (node.locked) rev;
}
