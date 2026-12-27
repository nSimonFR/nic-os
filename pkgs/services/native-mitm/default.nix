# native-mitm: the TLS-intercepting proxy behind hosts/rpi5/network/tailnet-mitm.nix
# and home/claude-aperture-shim.nix, in place of two mitmdump daemons.
{
  lib,
  stdenv,
  rustPlatform,
  aws-lc,
  pkg-config,
  openssl,
  python3,
  writeShellApplication,
  mitmproxy,
  iproute2,
  iptables,
  util-linux,
  nginx,
  oha,
}:
let
  python = python3.withPackages (ps: [
    ps.cryptography
    ps.h2
  ]);
  # Against the real mitmdump, on synthetic traffic, in throwaway namespaces.
  against =
    package: script:
    writeShellApplication {
      name = "native-mitm-${script}";
      runtimeInputs = [
        mitmproxy
        iproute2
        iptables
        util-linux
        nginx
        oha
      ];
      text = ''
        exec ${python}/bin/python3 -B ${./compare}/${script}.py "''${1:-.}" ${lib.getExe package}
      '';
    };
in
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "native-mitm";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./src
      ./tests
    ];
  };
  cargoLock.lockFile = ./Cargo.lock;

  nativeBuildInputs = [ pkg-config ];
  # Its security fixes come with nixpkgs, not with Cargo.lock.
  buildInputs = [ aws-lc ];

  nativeCheckInputs = [ openssl ];
  # The end-to-end suite reads /proc.
  doCheck = stdenv.hostPlatform.isLinux;

  passthru = lib.genAttrs [ "compare" "bench" ] (against finalAttrs.finalPackage);

  meta = {
    description = "Small TLS-intercepting proxy for tailnet clients and Claude Code";
    license = lib.licenses.mit;
    mainProgram = "native-mitm";
    platforms = lib.platforms.unix;
  };
})
