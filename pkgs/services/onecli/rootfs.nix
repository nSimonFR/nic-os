# Unpacks an upstream image into a tree for systemd's RootDirectory=. The images are
# musl builds (the API loads a musl Prisma engine), so they keep their own libc.
{
  lib,
  stdenvNoCC,
  gnutar,
  jq,
}:
{
  pname,
  version,
  image,
  extra,
}:
stdenvNoCC.mkDerivation {
  inherit pname version;
  src = image;
  dontUnpack = true;
  nativeBuildInputs = [
    gnutar
    jq
  ];
  installPhase = ''
    runHook preInstall
    mkdir image $out
    tar -xf "$src" -C image
    for layer in $(jq -r '.[0].Layers[]' image/manifest.json); do
      tar -xf "image/$layer" -C $out --no-same-permissions --exclude='dev/*'
    done
    chmod -R u+w $out
    ${extra}
    # Mount points: the store is read-only at run time.
    mkdir -p $out/{dev,proc,sys,tmp,run/postgresql,var/tmp,var/lib/onecli}
    rm -f $out/etc/{hosts,resolv.conf}
    touch $out/etc/{hosts,resolv.conf}
    runHook postInstall
  '';
  # Foreign rootfs: no store paths, shebangs or RPATHs to fix.
  dontFixup = true;
  meta = {
    description = "OneCLI, credential gateway for AI agents (${pname}, unpacked image)";
    homepage = "https://onecli.sh";
    license = lib.licenses.asl20;
    platforms = [ "aarch64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
