# A source pinned as a `flake = false` input in flake.nix, read from flake.lock.
#
#   pin = import ../pins.nix "calino-src";
#   version = pin.version;  # "0.43.0" from the tag `v0.43.0` in the input URL
#   src = pin.src;          # the locked tree, verified against its narHash
#
# The version lives only in the input URL, where Renovate bumps it. Read from the lock rather
# than `inputs` so a file stays `callPackage <file> { }`, which scripts/nix-fix-hashes.py
# builds. An input with no tag gets `0-unstable-<short rev>`.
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
