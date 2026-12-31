# OneCLI's Rust gateway, from upstream's image. Bumped with api.nix and the
# onecli-src tag in flake.nix (one Renovate group).
{
  callPackage,
  dockerTools,
}:
let
  # renovate: datasource=docker depName=ghcr.io/onecli/onecli-gateway
  version = "3.6.1";

  image = dockerTools.pullImage {
    imageName = "ghcr.io/onecli/onecli-gateway";
    finalImageName = "onecli-gateway";
    finalImageTag = version;
    arch = "arm64";
    imageDigest = "sha256:768548f52ba84b616ab441ce4f5b0481584c47dc6694593cd1d616936db73712";
    hash = "sha256-s/xWfY2seeRylsODfV9qrwnZXYmnVdfrGFTJj/hxQtM=";
    os = "linux";
  };
in
callPackage ./rootfs.nix { } {
  pname = "onecli-gateway";
  inherit version image;
  extra = "test -x $out/usr/local/bin/onecli-gateway";
}
