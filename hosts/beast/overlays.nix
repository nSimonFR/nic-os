# NixOS module: nixpkgs overlays for the BeAsT system.
# Mirrors hosts/rpi5/overlays.nix.
{ outputs, ... }:
{
  nixpkgs.overlays = [
    # This repo's own packages: pkgs/overlay.nix, exposed as outputs.overlays.nic-os.
    outputs.overlays.nic-os
  ];
}
