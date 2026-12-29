# ferrum: unofficial Rust port of the T3 Code server (ttulttul/Ferrum), run by
# shared/t3-server.nix. No releases, so it is pinned by commit.
{
  lib,
  stdenv,
  rustPlatform,
  fetchFromGitHub,
  pkg-config,
  cmake,
  perl,
}:
rustPlatform.buildRustPackage {
  pname = "ferrum";
  # no-renovate: no releases; bump by hand, with t3Version below and T3 itself.
  version = "0-unstable-2026-12-25";

  src = fetchFromGitHub {
    owner = "ttulttul";
    repo = "Ferrum";
    rev = "84f56d26bfb41ed895713991c2f6dd60a49b1d5a";
    hash = "sha256-BfheRezHleQHrs61kxJ82cSCrbM0AVewCOc6BPB6eRg=";
  };
  cargoHash = "sha256-sDtFQMvHFdcAsD0RkDi7jQ8ykEkjpTaUsQk7bmlYl7o=";

  # `t3_background_wait` works for Claude, and a restart that cuts off the awaited command
  # wakes the thread, as T3's own server does. Not sent upstream yet.
  patches = [ ./claude-background-waits.patch ];

  nativeBuildInputs = [
    pkg-config
    cmake
    perl
  ];
  dontUseCmakeConfigure = true;
  # cargo-setup-hook asks for the system libraries; upstream tests the bundled ones.
  preBuild = "unset LIBGIT2_NO_VENDOR LIBSQLITE3_SYS_USE_PKG_CONFIG";

  # The suites need Node, a T3 checkout and fake provider CLIs.
  doCheck = false;

  doInstallCheck = stdenv.buildPlatform.canExecute stdenv.hostPlatform;
  installCheckPhase = ''
    $out/bin/t3code-server --help >/dev/null
  '';

  # The T3 release it stands in for: its database, clients and CLI must match.
  passthru.t3Version = "0.1.17";

  meta = {
    description = "Unofficial Rust implementation of the T3 Code server";
    homepage = "https://github.com/ttulttul/Ferrum";
    license = lib.licenses.mit;
    mainProgram = "t3code-server";
    platforms = lib.platforms.linux;
  };
}
