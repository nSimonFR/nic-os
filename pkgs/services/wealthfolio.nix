# Wealthfolio, taken from the upstream image: a source build is ~910 crates plus a pnpm
# frontend on the Pi, and the release tarball is amd64 only. `wealthfolio-server` is static
# musl, so it runs on NixOS as is; we keep it and the prebuilt dist.
#
# After a Renovate bump, scripts/nix-fix-hashes.py refreshes `imageDigest` and `hash`.
# `finalImageTag = version` puts the version in the store path's name, so a stale digest is
# refetched instead of silently reusing the old image.
{
  lib,
  stdenvNoCC,
  dockerTools,
  gnutar,
  jq,
}:
let
  # renovate: datasource=docker depName=wealthfolio/wealthfolio
  version = "3.14.1";

  # docker.io/wealthfolio/wealthfolio:3.6.3, per-arch manifest digests.
  # `latest` pointed at these same digests when this was pinned.
  images = {
    aarch64-linux = {
      arch = "arm64";
      imageDigest = "sha256:083fc9542e855fa9f9ef67e3c67ab330bdea4ef8ff17e59f43ec722bff9c2530";
      hash = "sha256-oQCqM0de8FySiqexDGQgO6D+/472wfgBp/dI/diGWL8=";
    };
  };

  system = stdenvNoCC.hostPlatform.system;

  spec =
    images.${system}
      or (throw "wealthfolio: no pinned image digest for ${system}; add one to pkgs/services/wealthfolio.nix");

  image = dockerTools.pullImage {
    imageName = "wealthfolio/wealthfolio";
    finalImageName = "wealthfolio";
    finalImageTag = version;
    inherit (spec) imageDigest arch hash;
    os = "linux";
  };
in
stdenvNoCC.mkDerivation {
  pname = "wealthfolio";
  inherit version;

  src = image;
  dontUnpack = true;

  nativeBuildInputs = [
    gnutar
    jq
  ];

  # pullImage hands back a docker-archive tarball: manifest.json names the layer
  # tars in apply order. Walk them in that order so a file replaced by a later
  # layer wins, the same way a runtime would stack them.
  installPhase = ''
    runHook preInstall

    mkdir -p image rootfs
    tar -xf "$src" -C image

    for layer in $(jq -r '.[0].Layers[]' image/manifest.json); do
      tar -xf "image/$layer" -C rootfs
    done

    if [ ! -f rootfs/usr/local/bin/wealthfolio-server ]; then
      echo "wealthfolio: image ${version} has no usr/local/bin/wealthfolio-server" >&2
      exit 1
    fi
    if [ ! -f rootfs/app/dist/index.html ]; then
      echo "wealthfolio: image ${version} has no app/dist/index.html" >&2
      exit 1
    fi

    install -Dm755 rootfs/usr/local/bin/wealthfolio-server "$out/bin/wealthfolio-server"

    # The server serves the SPA itself, from WF_STATIC_DIR (default "dist",
    # relative to CWD — the module points at this path explicitly).
    mkdir -p "$out/share/wealthfolio"
    cp -r rootfs/app/dist "$out/share/wealthfolio/dist"

    runHook postInstall
  '';

  # The binary is static musl: nothing to patch, and autoPatchelf would only get
  # in the way. Stripping is skipped for the same reason — it buys ~nothing here
  # and risks touching a binary we did not build.
  dontStrip = true;
  dontPatchELF = true;

  passthru = { inherit image; };

  meta = {
    description = "Private, open-source investment and portfolio tracker (server edition)";
    homepage = "https://wealthfolio.app/";
    license = lib.licenses.agpl3Only;
    mainProgram = "wealthfolio-server";
    platforms = lib.attrNames images;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
