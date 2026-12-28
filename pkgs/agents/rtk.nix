# RTK rewrites verbose dev commands so an LLM sees far fewer tokens of output. Built from the
# `rtk-src` flake input (pkgs/pins.nix).
# nixpkgs' cargo hook sets LIBSQLITE3_SYS_USE_PKG_CONFIG=1, so it links the system sqlite
# despite rusqlite's `bundled` feature. lto + codegen-units=1 make it a heavy compile: on the
# rpi5, use `--max-jobs 1 -j1`.
{
  lib,
  rustPlatform,
  pkg-config,
  sqlite,
}:
let
  pin = import ../pins.nix "rtk-src";
in
rustPlatform.buildRustPackage {
  pname = "rtk";
  inherit (pin) version src;

  cargoLock.lockFile = "${pin.src}/Cargo.lock";

  nativeBuildInputs = [ pkg-config ];
  buildInputs = [ sqlite ];

  # Upstream's tests carry fixtures and shell out to real dev tools (git, cargo,
  # …) not present in the Nix sandbox; smoke-test the built binary instead.
  doCheck = false;

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/rtk --version
    runHook postInstallCheck
  '';

  meta = {
    description = "Rust Token Killer — CLI proxy that compresses dev-command output for LLMs";
    homepage = "https://github.com/rtk-ai/rtk";
    license = lib.licenses.asl20;
    mainProgram = "rtk";
    platforms = lib.platforms.unix;
  };
}
