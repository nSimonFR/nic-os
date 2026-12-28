# FreeReps, an Apple Health server. Upstream ships only a docker-compose stack; this is one Go
# binary with the React dashboard embedded, run by hosts/rpi5/life/freereps.nix.
#
# `server/web.go` embeds `web/dist`, which is not in the repo: `preBuild` copies `frontend`
# there before the compile.
#
# A tag bump moves `frontend.npmDepsHash` and `vendorHash`: scripts/nix-fix-hashes.py --write
# (`frontend` is in passthru for it). npmDepsHash is the same on both architectures.
{
  lib,
  buildGoModule,
  buildNpmPackage,
  go_1_27,
  nodejs_22,
}:

let
  pin = import ../pins.nix "freereps-src";
  inherit (pin) version src;

  # React 19 + Vite 6 + Tailwind 4. Output is a plain directory of static
  # assets; nothing here runs at runtime, it all ends up inside the Go binary.
  frontend = buildNpmPackage {
    pname = "freereps-web";
    inherit version src;
    sourceRoot = "source/server/web";

    npmDepsHash = "sha256-+2pu7GQAtoCq3rPce1/yx6TfUlG7F/5NnE+1Nmv4H/w=";

    nodejs = nodejs_22;
    npmBuildScript = "build"; # tsc -b && vite build

    # Vite/Rollup are memory-hungry and this box has ~600 MB free with earlyoom
    # armed; cap the heap so it leans on swap instead of being killed (same
    # guard as showmycards.nix and airtrail-nix).
    env.NODE_OPTIONS = "--max-old-space-size=2048";

    installPhase = ''
      runHook preInstall
      mkdir -p $out
      cp -R dist $out/dist
      runHook postInstall
    '';
  };

in
# go.mod says `go 1.27.1`; the default go is 1.26.
(buildGoModule.override { go = go_1_27; }) {
  pname = "freereps";
  inherit version src;

  modRoot = "server";
  vendorHash = "sha256-p1nhTnqUzDPN/7e8jQYO52kC68/+LjNCLQ7ZU6uj4PY=";

  # cmd/freereps-upload is a dev helper for replaying exports by hand; the
  # server binary carries the MCP mode (-mcp) and the migrator (-migrate-only).
  subPackages = [ "cmd/freereps" ];

  ldflags = [
    "-s"
    "-w"
    "-X"
    "main.Version=${version}"
  ];

  # pgx defaults its pool to numCPU, but db.go hardcodes `cfg.MaxConns = 16`.
  # The rpi5 runs ONE shared Postgres with max_connections = 60 (databases.nix)
  # that Immich alone holds ~19 idle connections against, and each backend cost
  # 17–23 MB RSS when measured on this box. 16 more is a quarter of the
  # cluster's connection budget and ~240 MB for a single-user health dashboard.
  # MinConns is 0, so this only ever bites under concurrent load — which is
  # exactly when the box can least afford it.
  postPatch = ''
    substituteInPlace server/internal/storage/db.go \
      --replace-fail 'cfg.MaxConns = 16' 'cfg.MaxConns = 4'

    # GetSourcePriorities accumulates into a `var result []SourcePriorityRule`,
    # which stays NIL when the source_priority table has no rows for the user —
    # and Go marshals a nil slice to JSON `null`, not `[]`. The dashboard's
    # SourcesTab.tsx then does `config.data.rules.find(...)` unguarded (its `?.`
    # is on `data`, not on `rules`) and the whole Settings → Sources tab dies
    # with "can't access property find, h.rules is null".
    #
    # That is the DEFAULT state, not an edge case: nothing seeds source_priority,
    # so every fresh install hits it the first time the tab is opened. Seeding a
    # row would paper over it until someone deleted their rules again; making the
    # empty result serialize as `[]` is the actual fix, and is what the field's
    # own type promises.
    substituteInPlace server/internal/storage/source_priority.go \
      --replace-fail 'var result []SourcePriorityRule' 'result := []SourcePriorityRule{}'
  '';

  # buildGoModule cd's into $modRoot during configurePhase, so cwd is already
  # `server` here — which is exactly where web.go expects `web/dist`.
  preBuild = ''
    mkdir -p web/dist
    cp -R ${frontend}/dist/. web/dist/
  '';

  # The vendor derivation inherits these attributes. Drop preBuild, or `go mod download` depends
  # on the whole Vite build; drop postPatch (only .go files), or every source patch re-downloads
  # all the modules.
  overrideModAttrs = _: {
    preBuild = null;
    postPatch = null;
  };

  # `RunMigrations(dsn, "migrations")` (internal/storage/db.go) resolves a
  # RELATIVE path, so the migrations have to sit next to a WorkingDirectory the
  # unit can point at. hosts/rpi5/life/freereps.nix sets
  # WorkingDirectory=${freereps}/share/freereps for exactly this.
  postInstall = ''
    mkdir -p $out/share/freereps
    cp -R ${src}/server/migrations $out/share/freereps/migrations
  '';

  # `go test ./...` needs a live TimescaleDB for the storage suite (see
  # server/Makefile's separate `test-integration` target, and the plain `test`
  # target still touches internal/storage). Not worth a service container in
  # the sandbox on a 4 GB box.
  doCheck = false;

  # nix-fix-hashes.py builds `frontend.npmDeps` to recompute npmDepsHash.
  passthru = { inherit frontend; };

  meta = {
    description = "Self-hosted Apple Health data server with dashboard and MCP interface";
    homepage = "https://github.com/meltforce/FreeReps";
    license = lib.licenses.mit;
    mainProgram = "freereps";
    platforms = lib.platforms.linux;
  };
}
