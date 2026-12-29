# claabs/epicgames-freegames-node — finds unclaimed Epic Games Store free games and
# sends a checkout link: the claim itself stays manual (Epic's captcha).
# `node src/index.ts` performs exactly ONE pass and exits; the upstream Docker
# entrypoint's internal cron is deliberately unused.
#
# Service module (timer, state dir, config.json, captcha portal, Telegram):
# hosts/rpi5/life/epicgames-freegames.nix.
{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  makeWrapper,
  nodejs_26,
  xvfb-run,
}:

buildNpmPackage rec {
  pname = "epicgames-freegames-node";
  # renovate: datasource=github-releases depName=claabs/epicgames-freegames-node extractVersion=^v(?<version>.+)$
  version = "6.0.0";
  src = fetchFromGitHub {
    # Version in the name so a stale `hash` fails loudly.
    # See "Fixed-output names" in pkgs/README.md.
    name = "${pname}-${version}-source";
    owner = "claabs";
    repo = "epicgames-freegames-node";
    tag = "v${version}";
    hash = "sha256-pgsKageiTVG4ACOnVoB+XHVqmcX/IF8bHScnJpRP0o0=";
  };
  npmDepsHash = "sha256-NCBA43wCdHAA1lT1pqS+MxMO35eMg9H4tNPnEzDCQrU=";
  nodejs = nodejs_26;

  # notices.ts: one Telegram message per game with its picture, not a daily link to all.
  # Upstream runs the browser Playwright downloads; use the system Chromium.
  postPatch = ''
    cp ${./epicgames-freegames/notices.ts} src/notices.ts
    cp ${./epicgames-freegames/notices.test.ts} src/notices.test.ts
    substituteInPlace src/common/playwright.ts --replace-fail \
      "channel: os.arch() === 'arm64' ? 'chromium' : 'chrome'," \
      "executablePath: process.env.CHROMIUM_PATH,"
    sed -i "/^import os from 'node:os';$/d" src/common/playwright.ts
  '';

  # Node runs the TypeScript sources directly; upstream's build only type-checks.
  dontNpmBuild = true;
  dontNpmInstall = true;
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    node --test src/notices.test.ts
    runHook postCheck
  '';
  nativeBuildInputs = [ makeWrapper ];
  # The browser runs with a window (headless gets detected), hence Xvfb.
  installPhase = ''
    runHook preInstall
    npm prune --omit=dev --ignore-scripts
    mkdir -p $out/{bin,lib/epicgames-freegames}
    cp -r src node_modules package.json $out/lib/epicgames-freegames/
    makeWrapper ${lib.getExe xvfb-run} $out/bin/epicgames-freegames \
      --add-flags "-a ${lib.getExe nodejs_26} --import $out/lib/epicgames-freegames/src/notices.ts" \
      --add-flags "$out/lib/epicgames-freegames/src/index.ts"
    runHook postInstall
  '';

  meta = {
    description = "Send checkout links for unclaimed Epic Games Store free games";
    homepage = "https://github.com/claabs/epicgames-freegames-node";
    license = lib.licenses.mit;
    mainProgram = "epicgames-freegames";
  };
}
