# ShowMyCards, built from the `showmycards-src` input: the only published image is amd64.
# Two wrappers for hosts/rpi5/life/showmycards.nix: showmycards-backend (Go, SQLite) and
# showmycards-frontend (SvelteKit adapter-node).
#
# ⚠ LOCKFILE: upstream only ships bun.lock, and bun mis-extracts daisyui, so we vendor an npm
#   lockfile. After bumping the source, regenerate showmycards-package-lock.json:
#     cp <src>/frontend/package.json /tmp/fe && cd /tmp/fe &&
#     npm install --package-lock-only --legacy-peer-deps
#
# ⚠ HASH: after a go.sum change, set `vendorHash` to lib.fakeHash, build, paste the `got:`.
#
# ⚠ GO TOOLCHAIN: go.mod often asks for a newer 1.26.x patch than nixpkgs has, and the sandbox
#   can't download one. postPatch rewrites the directive to our version (patch releases add no
#   language features); the grep after it fails the build if that no longer matches.
{
  lib,
  stdenv,
  showmycards-src,
  buildGoModule,
  go,
  gcc,
  nodejs_22,
  importNpmLock,
  makeWrapper,
}:

let
  pname = "showmycards";
  # nixpkgs "unstable" convention: <last release>-unstable-<commit date>, because
  # showmycards-src is pinned to a commit past v0.3.0, not to a tag. See the
  # ⚠ PINNED TO A COMMIT note in flake.nix; keep both in lock-step.
  version = "0.3.0-unstable-2026-07-20";
  src = showmycards-src;

  # ── Go backend (cgo: mattn/go-sqlite3) ────────────────────────────────────
  backend = (buildGoModule.override { inherit go; }) {
    pname = "showmycards-backend";
    inherit version src;
    modRoot = "backend";
    vendorHash = "sha256-8Vf5/C9qhZ1mJTrFibx5QVCV0IyCs1FBg9kncbB0Vhw=";
    nativeBuildInputs = [ gcc ];
    env.CGO_ENABLED = "1";
    ldflags = [
      "-X"
      "backend/version.Version=${version}"
    ];

    # For the import to finish on the rpi5:
    #   1. The HTTP timeout covers the whole streamed import: upstream's 30 min stopped at 181000
    #      cards. 6 h still bounds a stuck transfer.
    #   2. Keep only en + fr: 171158 of 535598 rows. (`default_cards` has no French printings.)
    # One-liners, because Nix strings rewrite the leading whitespace of tab-indented Go.
    postPatch = ''
      substituteInPlace backend/services/bulk_data.go \
        --replace-fail 'Timeout: 30 * time.Minute' 'Timeout: 6 * time.Hour' \
        --replace-fail 'batch = append(batch, card)' 'if card.Lang != "en" && card.Lang != "fr" { continue }; batch = append(batch, card)'
      sed -i -E 's/^go 1\.26\.[0-9]+$/go ${go.version}/' backend/go.mod
      grep -qx 'go ${go.version}' backend/go.mod
    '';

    # Upstream tests hit the network / fixtures; skip for the packaged build.
    doCheck = false;
  };

  # ── Frontend node_modules, offline from the vendored lockfile ──────────────
  mkNpmModules =
    { name, npmFlags }:
    importNpmLock.buildNodeModules {
      nodejs = nodejs_22;
      package =
        let
          pkg = lib.importJSON "${src}/frontend/package.json";
        in
        # importNpmLock rewrites direct deps to store paths, so an override that
        # repeats a direct dependency's range (vite) must refer to it instead.
        pkg
        // {
          overrides = pkg.overrides // {
            vite = "$vite";
          };
        };
      packageLock = lib.importJSON ./showmycards-package-lock.json;
      derivationArgs = {
        pname = "showmycards-frontend-${name}";
        inherit version;
        npmFlagsArray = npmFlags;
        # Skip browser binary downloads pulled by some devDeps (playwright).
        PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD = "1";
      };
    };

  # Full tree (dev + prod) used to run `vite build`.
  depsBuild = mkNpmModules {
    name = "deps-build";
    npmFlags = [ "--legacy-peer-deps" ];
  };

  # Production-only tree shipped at runtime. adapter-node keeps `dependencies`
  # external (see frontend package.json), so `node build` needs them present.
  depsProd = mkNpmModules {
    name = "deps-prod";
    npmFlags = [
      "--legacy-peer-deps"
      "--omit=dev"
    ];
  };

in
stdenv.mkDerivation {
  inherit pname version;
  dontUnpack = true;

  nativeBuildInputs = [
    nodejs_22
    makeWrapper
  ];

  buildPhase = ''
    runHook preBuild
    export HOME=$TMPDIR
    cp -R ${src}/frontend/. ./frontend
    chmod -R u+w frontend
    cd frontend
    cp -R ${depsBuild}/node_modules ./node_modules
    chmod -R u+w node_modules
    # node_modules/.bin shebangs are `#!/usr/bin/env node`; /usr/bin/env doesn't
    # exist in the pure build sandbox. Rewrite to the store node.
    patchShebangs node_modules
    export NODE_ENV=production
    # Vite/Rollup are memory-hungry; cap heap so the rpi5 leans on swap rather
    # than being OOM-killed mid-build (same guard as airtrail-nix).
    export NODE_OPTIONS=--max-old-space-size=3072
    npm run build
    cd ..
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    fdir=$out/share/showmycards/frontend
    mkdir -p "$fdir" $out/bin
    cp -R frontend/build         "$fdir/build"
    cp    frontend/package.json  "$fdir/package.json"
    cp -R ${depsProd}/node_modules "$fdir/node_modules"

    # Frontend: `node build` from the adapter-node output dir.
    makeWrapper ${nodejs_22}/bin/node $out/bin/showmycards-frontend \
      --add-flags "$fdir/build" \
      --chdir "$fdir"

    # Backend: force HTTP/1.1 for the large streamed Scryfall bulk import —
    # Go's HTTP/2 client chokes on the ~multi-GB all_cards gzip stream with
    # "PROTOCOL_ERROR" on the rpi5 (observed during the throwaway test).
    makeWrapper ${backend}/bin/backend $out/bin/showmycards-backend \
      --set GODEBUG http2client=0

    # The tygo-generated TypeScript types are the only machine-readable
    # description of this API — upstream's DEVELOPMENT.md advertises Swagger at
    # /swagger, but there is no backend/docs, no @Router annotations, and the
    # route 404s. Ship them so hosts/rpi5/showmycards.nix can surface them at a stable
    # /etc path for the `showmycards` agent skill to read: request/response
    # shapes and the limit constants then track the pinned source automatically
    # instead of rotting in hand-written prose.
    install -Dm444 ${src}/frontend/src/lib/types/api.ts    $out/share/showmycards/api/api.ts
    install -Dm444 ${src}/frontend/src/lib/types/models.ts $out/share/showmycards/api/models.ts
    runHook postInstall
  '';

  meta = {
    description = "Self-hosted Magic: The Gathering collection manager (from source)";
    homepage = "https://showmy.cards";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
