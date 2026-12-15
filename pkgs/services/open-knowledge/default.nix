# inkeep/open-knowledge — markdown knowledge base: web editor + MCP over a plain .md folder.
#
# The npm tarball ships no lockfile, so package.json/package-lock.json here are a one-dep
# wrapper. The version installed is the one in package.json and the lock, so `version`
# is read from there: Renovate's npm manager bumps both (renovate.json). By hand:
# edit package.json, then `npm install --package-lock-only --ignore-scripts`.
# Service module: hosts/rpi5/knowledge/open-knowledge.nix.
{
  lib,
  buildNpmPackage,
  makeWrapper,
  importNpmLock,
  nodejs_24,
  git,
  perl,
}:

buildNpmPackage {
  pname = "open-knowledge";
  version = (lib.importJSON ./package.json).dependencies."@inkeep/open-knowledge";
  src = ./.;
  nodejs = nodejs_24;
  # Read from package-lock.json: no hash to re-pin when a lock refresh or a security
  # bump changes it.
  npmDeps = importNpmLock { npmRoot = ./.; };
  inherit (importNpmLock) npmConfigHook;
  # @parcel/watcher's install script compiles from source; its prebuilt platform package
  # is already in the lock, and chokidar covers the rest.
  npmFlags = [ "--ignore-scripts" ];
  dontNpmBuild = true;
  dontNpmInstall = true;
  nativeBuildInputs = [
    makeWrapper
    perl
  ];

  # Its git calls pass `.env({GIT_DIR: …})`, which replaces the whole environment: no PATH,
  # so `spawn git ENOENT` and edit history is silently disabled. Give them PATH and HOME.
  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/open-knowledge $out/bin
    cp -r node_modules $out/lib/open-knowledge/
    dist=$out/lib/open-knowledge/node_modules/@inkeep/open-knowledge/dist
    perl -pi -e 's/(?<!process\.env,)\{GIT_DIR:/{PATH:process.env.PATH,HOME:process.env.HOME,GIT_DIR:/g' $dist/*.mjs
    if grep -qP '(?<!process\.env,)\{GIT_DIR:' $dist/*.mjs; then
      echo "git env patch did not apply" >&2; exit 1
    fi
    grep -q 'PATH:process.env.PATH,HOME:process.env.HOME,GIT_DIR' $dist/*.mjs
    makeWrapper ${lib.getExe nodejs_24} $out/bin/open-knowledge \
      --add-flags "$dist/cli.mjs" \
      --prefix PATH : ${lib.makeBinPath [ git ]}
    runHook postInstall
  '';

  meta = {
    description = "Markdown knowledge base with a web editor and MCP server";
    homepage = "https://github.com/inkeep/open-knowledge";
    license = lib.licenses.gpl3Only;
    mainProgram = "open-knowledge";
  };
}
