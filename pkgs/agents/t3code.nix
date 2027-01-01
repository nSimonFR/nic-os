# t3 — the T3 Code CLI and headless server (pingdotgg/t3code), from the
# release archive that upstream's install.sh unpacks into ~/.t3/runtime.
#
# `t3` is a Node single-executable app: the JS bundle rides in an ELF note, so
# patchelf is safe (verified on 0.0.45) but strip is not.
#
# linux-arm64 runs the rpi5 server; linux-x64 runs beast's (hosts/beast/t3code.nix,
# upstream's archive as is, without the fork's changes); darwin-arm64 only gives
# the Mac a CLI (linear-t3-relay mints pairing codes with it), the Mac's server is
# the desktop app. Bumps come from Renovate; `t3 update` must not be used, it installs a
# second copy under ~/.t3/runtime.
#
# Tracks the stable channel, like ./t3code-desktop.nix: the server and the Mac
# app must run the same version or the app loses its sessions over T3 Connect.
#
# linux-arm64 comes from the nSimonFR-ai/t3code `-issues.N` release instead: the
# same release plus the fork's small changes (its spec.md: a setting to mute
# notification sounds while the screen is locked, one Linear key per project,
# Claude artifact watchers, Codex limit bars from the gate's quota source, the
# host's battery in the machine load panel).
# The fork carried the Issues stack up to 0.1.10; upstream ships Issues since 0.1.11. A database
# written by those builds needs ~/.t3/backups/t3-fork-exit.sql before its first
# start on 0.1.11. .github/workflows/t3code-fork-release.yml builds the release
# and pins the hashes on the bump PR.
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  vulkan-loader,
}:
let
  # renovate: datasource=github-releases depName=pingdotgg/t3code extractVersion=^v(?<version>.+)$
  version = "0.1.17";
  # The fork's rebuild of that version: a change to the fork between two
  # upstream releases ships as -issues.2, .3… Its PR triggers the fork release
  # workflow, which reads this line. A Renovate bump keeps the number; it only
  # names the release.
  forkRelease = 4;
  forkTag = "v${version}-issues.${toString forkRelease}";
  platform =
    if stdenv.hostPlatform.isDarwin then
      "darwin-arm64"
    else if stdenv.hostPlatform.isAarch64 then
      "linux-arm64"
    else
      "linux-x64";
  # Names the musl variants of the native libraries in the archive.
  cpu = if stdenv.hostPlatform.isAarch64 then "arm64" else "x64";
  sources = {
    linux-arm64 = {
      url = "https://github.com/nSimonFR-ai/t3code/releases/download/${forkTag}/t3-${version}-issues-linux-arm64.tar.gz";
      hash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
    };
    linux-x64 = {
      url = "https://github.com/pingdotgg/t3code/releases/download/v${version}/t3-${version}-linux-x64.tar.gz";
      hash = "sha256-v09ftCfMxE2YD2eIQlL+vI809ZAqwHc0wcrCsrM/My4=";
    };
    darwin-arm64 = {
      url = "https://github.com/pingdotgg/t3code/releases/download/v${version}/t3-${version}-darwin-arm64.tar.gz";
      hash = "sha256-YC/V53UV4w8EyfGwi34upvShzYoytPN10NZp3QMPjOw=";
    };
  };
in
stdenv.mkDerivation {
  pname = "t3code";
  inherit version;

  src = fetchurl {
    name = "t3-${version}-${platform}.tar.gz";
    inherit (sources.${platform}) url hash;
  };

  nativeBuildInputs = lib.optionals stdenv.hostPlatform.isLinux [ autoPatchelfHook ];
  # libstdc++ and libatomic, for t3 itself and node-pty's pty.node; libvulkan for
  # the transcribe-cpp ggml-vulkan backend.
  buildInputs = lib.optionals stdenv.hostPlatform.isLinux [
    stdenv.cc.cc.lib
    vulkan-loader
  ];

  dontStrip = true;

  # The binary resolves node_modules/, client/ and resource-monitor/ beside its
  # real path, so the tree stays whole under libexec.
  installPhase = ''
    runHook preInstall

    # Alpine variants of libs the gnu ones already cover; they would fail autoPatchelf.
    rm -rf \
      node_modules/@ff-labs/fff-bin-linux-${cpu}-musl \
      node_modules/@koromix/koffi-linux-${cpu}/musl_${cpu} \
      node_modules/@yuuang/ffi-rs-linux-${cpu}-musl

    mkdir -p $out/libexec $out/bin
    cp -r . $out/libexec/t3code
    ln -s $out/libexec/t3code/t3 $out/bin/t3

    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/t3 --version | grep -qF '${version}'
    runHook postInstallCheck
  '';

  # t3code-desktop.nix downloads the Mac app from the same release.
  passthru = { inherit forkTag; };

  meta = {
    description = "T3 Code CLI and headless server";
    homepage = "https://github.com/pingdotgg/t3code";
    license = lib.licenses.mit;
    mainProgram = "t3";
    platforms = [
      "aarch64-linux"
      "x86_64-linux"
      "aarch64-darwin"
    ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
