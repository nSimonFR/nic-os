# Tender — a RomM library as Steam shortcuts (github.com/danielcopper/romm-tender, GPL-3.0).
# Pinned by the `romm-tender-src` flake input; when it moves, pnpmDeps.hash moves too.
{
  lib,
  stdenv,
  cacert,
  makeWrapper,
  nodejs_24,
  pnpm_10,
  python313,
}:
let
  pin = import ../pins.nix "romm-tender-src";
in
stdenv.mkDerivation (finalAttrs: {
  pname = "romm-tender";
  inherit (pin) version src;

  patches = [
    ./romm-tender-steam-account.patch
    # The start-up check read Steam's collections at "Who's playing?", which broke the Library page.
    ./romm-tender-login-screen.patch
    # Steam also lists the shortcuts of the account's other online machines: Tender took them for its own.
    ./romm-tender-other-machines.patch
  ];

  pnpmRoot = "frontend";
  pnpmDeps = pnpm_10.fetchDeps {
    # The version in the name: a stale hash then fails instead of serving old deps.
    pname = "${finalAttrs.pname}-${finalAttrs.version}";
    inherit (finalAttrs) version src;
    sourceRoot = "source/frontend";
    fetcherVersion = 3;
    hash = "sha256-Ps2YhgPy+188TS76sogz/AW3bEVAR8Pz8at0wq9/gxs=";
  };

  nativeBuildInputs = [
    makeWrapper
    nodejs_24
    pnpm_10
    pnpm_10.configHook
  ];

  buildPhase = ''
    runHook preBuild
    pnpm -C frontend build
    runHook postBuild
  '';

  # TENDER_CODE_DIR stays unset: it is what would let Tender offer to update itself.
  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/romm-tender
    cp -r backend dist bin defaults version.txt LICENSE THIRD-PARTY-NOTICES.md $out/lib/romm-tender/
    makeWrapper ${python313}/bin/python3 $out/bin/romm-tender \
      --add-flags $out/lib/romm-tender/backend/main.py \
      --set PYTHONDONTWRITEBYTECODE 1 \
      --set-default SSL_CERT_FILE ${cacert}/etc/ssl/certs/ca-bundle.crt
    runHook postInstall
  '';

  # Steam runs bin/tender-rom-launcher with its overlay in LD_PRELOAD: nixpkgs' bash dies on it
  # (no libGL), /bin/bash does not.
  dontPatchShebangs = true;

  # The prebuilt .so files run in SteamOS's and nixpkgs' glibc alike.
  dontPatchELF = true;
  dontStrip = true;

  meta = {
    description = "RomM library in Steam, played through RetroDECK";
    homepage = "https://github.com/danielcopper/romm-tender";
    license = lib.licenses.gpl3Only;
    mainProgram = "romm-tender";
  };
})
