# OneCLI's Node API, from upstream's image, plus the SQL migrations from the source
# tag: the image carries Prisma's CLI but not the migrations.
{
  lib,
  callPackage,
  dockerTools,
}:
let
  # renovate: datasource=docker depName=ghcr.io/onecli/onecli-api
  version = "3.6.1";
  pin = import ../../pins.nix "onecli-src";

  image = dockerTools.pullImage {
    imageName = "ghcr.io/onecli/onecli-api";
    finalImageName = "onecli-api";
    finalImageTag = version;
    arch = "arm64";
    imageDigest = "sha256:e9cc63b5a7edb09bdfeb3c8f7338f1de7783e306c7c07dc88a35289714146b10";
    hash = "sha256-T4oYQoZQ2/qApj4uNkTV7NthGrxN9sADXcPknY/6nqw=";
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
