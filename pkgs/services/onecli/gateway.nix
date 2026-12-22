# OneCLI's Rust gateway, from upstream's image. Bumped with api.nix and the
# onecli-src tag in flake.nix (one Renovate group).
{
  callPackage,
  dockerTools,
}:
let
  # renovate: datasource=docker depName=ghcr.io/onecli/onecli-gateway
  version = "3.5.0";

  image = dockerTools.pullImage {
    imageName = "ghcr.io/onecli/onecli-gateway";
    finalImageName = "onecli-gateway";
    finalImageTag = version;
    arch = "arm64";
    imageDigest = "sha256:ab1d00ca42bc1aadbec8a3119dcb03086f1267037fe5d9d00141691c59e76ff6";
    hash = "sha256-oaPQScWTA6sjHkCO/0Gp64Dz9WKt7rPP8bU5YlvN79M=";
    os = "linux";
  };
in
callPackage ./rootfs.nix { } {
  pname = "onecli-gateway";
  inherit version image;
  extra = "test -x $out/usr/local/bin/onecli-gateway";
}
