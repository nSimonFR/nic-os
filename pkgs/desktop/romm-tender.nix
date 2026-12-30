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
  # Sync by itself each time it starts (tender-sync-on-start.ts).
  syncOnStart ? false,
}:
let
  pin = import ../pins.nix "romm-tender-src";
in
stdenv.mkDerivation (finalAttrs: {
  pname = "romm-tender";
  inherit (pin) version src;

  # play-notes: no "content was not checked" line under Play for every disc image, and room
  # for the real warnings there in the Clean Gameview theme.
  patches = [
    ./romm-tender-steam-account.patch
    ./romm-tender-play-notes.patch
  ];

  # 1. The start-up check reads Steam's collections even at "Who's playing?": Steam keeps the
  #    error and the Library page crashes after sign-in. Skip it when Steam is not ready.
  # 2. Steam also lists the shortcuts of the account's other online machines: not ours to adopt.
  postPatch = ''
    substituteInPlace frontend/src/index.tsx --replace-fail \
      'const report = checkSteamInternals(' \
      'if (!inTime) return; const report = checkSteamInternals('
    substituteInPlace frontend/src/utils/steamShortcuts.ts --replace-fail \
      'const appIds = Array.from(deckApps.keys());' \
      'const appIds = Array.from(deckApps.keys()).filter((id) => { const app = (typeof appStore === "undefined" ? null : appStore.GetAppOverviewByAppID(id)) as any; return !app?.per_client_data?.length || app.local_per_client_data; });'
  ''
  + lib.optionalString syncOnStart ''
    cp ${./tender-sync-on-start.ts} frontend/src/utils/syncOnStart.ts
    substituteInPlace frontend/src/index.tsx \
      --replace-fail 'import { detach } from "./utils/detach";' \
        'import { detach } from "./utils/detach"; import { syncOnStart } from "./utils/syncOnStart";' \
      --replace-fail 'detach(releaseRead);' 'detach(releaseRead); detach(syncOnStart());'
  '';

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
