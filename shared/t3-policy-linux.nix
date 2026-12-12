# The shared T3 policy (t3-policy.nix) on a Linux T3 server (rpi5, beast).
# Read at startup only: `sudo systemctl restart t3code`.
{ lib, username, ... }:
{
  environment.etc."t3code/policy.json".text = builtins.toJSON (
    import ./t3-policy.nix {
      inherit lib;
      server = true;
      claudeBinary = "/etc/profiles/per-user/${username}/bin/claude";
    }
  );
}
