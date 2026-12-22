# OneCLI's Node API, from upstream's image, plus the SQL migrations from the source
# tag: the image carries Prisma's CLI but not the migrations.
{
  lib,
  callPackage,
  dockerTools,
}:
let
  # renovate: datasource=docker depName=ghcr.io/onecli/onecli-api
  version = "3.5.0";
  pin = import ../../pins.nix "onecli-src";

  image = dockerTools.pullImage {
    imageName = "ghcr.io/onecli/onecli-api";
    finalImageName = "onecli-api";
    finalImageTag = version;
    arch = "arm64";
    imageDigest = "sha256:83ddbfae49fb6aabf26117c73c026bcac956d56eae67c00753328c0195ac35a2";
    hash = "sha256-Th1om+TXnn/jm5YY++A9fc4L3qPPsk4QjVzxZ3uDi+A=";
    os = "linux";
  };
in
assert lib.assertMsg (
  pin.version == version
) "onecli: the API image is ${version} but onecli-src is ${pin.version}; bump both";
callPackage ./rootfs.nix { } {
  pname = "onecli-api";
  inherit version image;
  extra = ''
    test -f $out/app/apps/api-server/dist/index.mjs
    test -f $out/app/node_modules/prisma/build/index.js
    rm -rf $out/usr/local/{include,lib/node_modules} $out/opt/yarn*
    mkdir -p $out/app/prisma
    cp -r ${pin.src}/packages/db/prisma/. $out/app/prisma/
  '';
}
