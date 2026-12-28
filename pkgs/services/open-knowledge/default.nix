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

    # After a server restart the tab fetches the new instance id once (5 s timeout). When that
    # fails, its settings documents retry with the old id every ~20 s until a reload, which
    # keeps the server awake: retry the fetch instead, 12 times 5 s apart.
    perl -pi -e 's/(\{let (\w+);)try\{(\2=await fetch\(`\$\{\w+\}\/api\/server-info`,\{signal:AbortSignal\.timeout\(5e3\)\}\))\}catch\{return\}if\(!\2\.ok\)return;/$1for(let i=0;;i++){$2=void 0;try{$3}catch{}if($2&&$2.ok)break;if(i>=12)return;await new Promise(e=>setTimeout(e,5e3))}/' \
      $dist/public/assets/DocumentContext-*.js
    grep -q 'if(i>=12)return;await new Promise' $dist/public/assets/DocumentContext-*.js

    # Node's default heap limit here is 2.2 GiB: ~115 MiB of live data, 604 MiB peak
    # (2026-12-28). A flag, not NODE_OPTIONS, which the agents it spawns would inherit.
    makeWrapper ${lib.getExe nodejs_24} $out/bin/open-knowledge \
      --add-flags "--max-old-space-size=256 $dist/cli.mjs" \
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
