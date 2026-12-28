# The shared T3 policy (t3-policy.nix) on a Linux T3 server (rpi5, beast).
# Read at startup only: `sudo systemctl restart t3code`.
{
  config,
  lib,
  username,
  ...
}:
let
  policy = import ./t3-policy.nix {
    inherit lib;
    server = true;
    home = "/home/${username}";
    claudeBinary = "/etc/profiles/per-user/${username}/bin/claude";
    apertureCodemode = "/etc/profiles/per-user/${username}/bin/aperture-codemode";
  };
in
{
  # Host-only policy keys, added to (or replacing) the shared ones.
  options.t3Policy.extraSettings = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    description = "Extra T3 policy settings for this host, as `{ value; locked; }` entries.";
  };

  config.environment.etc."t3code/policy.json".text = builtins.toJSON (
    policy // { settings = policy.settings // config.t3Policy.extraSettings; }
  );
}
