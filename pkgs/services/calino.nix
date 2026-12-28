# Calino, a browser-only CalDAV/CardDAV client: the output is a static `vite build`, served by
# hosts/rpi5/knowledge/calino.nix.
#
# After a tag bump, `pnpmDeps.hash` moves too: scripts/nix-fix-hashes.py.
#
# ⚠ package.json pins pnpm@10.30.3 and we build with a newer 10.x. The fetcher, the config hook
#   and buildPhase each disable `manage-package-manager-versions`, or pnpm tries to download
#   10.30.3 in the sandbox. Suspect this first if a phase breaks.
{
  lib,
  stdenv,
  nodejs_24,
  pnpm_10,
  # The public origin Calino is served at, baked into index.html at build time
  # (canonical link, OG/Twitter cards, JSON-LD). MUST NOT end in a slash — the
  # template interpolates `%VITE_SITE_URL%/`. hosts/rpi5/knowledge/calino.nix passes the
  # publicUrl derived from the port it declares.
  siteUrl ? "http://localhost",
}:

let
  pin = import ../pins.nix "calino-src";
in
stdenv.mkDerivation (finalAttrs: {
  pname = "calino";
  inherit (pin) version src;

  pnpmDeps = pnpm_10.fetchDeps {
    inherit (finalAttrs) version src;
    # ⚠ THE SAME DESYNC TRAP AS `src`, AND IT BIT THE 0.33.4 → 0.33.6 BUMP.
    # fetchPnpmDeps hardcodes `name = "${pname}-pnpm-deps"` and drops `version`
    # on the floor, so with a bare pname every version shares ONE store path:
    # 0.33.6 moved pnpm-lock.yaml (tsdav 2.3.3) yet the stale hash still
    # "built" — it just re-served 0.33.4's already-realised deps. Folding the
    # version into pname is what makes a forgotten hash a build failure instead
    # of a silent old-tree install. (See known_issue_nix_fod_hash_desync.)
    pname = "${finalAttrs.pname}-${finalAttrs.version}";
    # 3 = reproducible tarball. `pnpm install --force` in the fetcher pulls
    # every platform's optional deps, so unlike the npm-install FODs in
    # showmycards.nix this hash is ONE value across aarch64 and x86_64 — no
    # per-system attrset needed.
    fetcherVersion = 3;
    hash = "sha256-ou6ioPom+UFCFqEAOFkpZDW8xOpZiLFd/sSOAvQLs1M=";
  };

  nativeBuildInputs = [
    nodejs_24
    pnpm_10
    pnpm_10.configHook
  ];

  # sabre-based servers answer 412, not 404, to a conditional DELETE of an object already gone.
  # Calino always sends If-Match and only forgives 404/410, so such an event could never be
  # deleted from the UI. Still open upstream at 0.33.6.
  #
  # A 412 can also be a real conflict, so the patch probes first: only a definitive 404/410 on
  # HEAD counts as deleted.
  #
  # After a bump, check the PWA is still on: `enableServiceWorker:!0` in the built bundle.
  postPatch = ''
    substituteInPlace src/features/caldav/client/CalDAVClient.ts \
      --replace-fail \
    "    // 404/410 mean the resource is already gone — the outcome a delete wants." \
    "    if (response?.status === 412) {
      const probe = await this.proxyFetch(eventUrl, {
        method: 'HEAD',
        headers: { Authorization: this.authHeader },
      }).catch(() => null)
      if (probe && (probe.status === 404 || probe.status === 410)) return
    }
    // 404/410 mean the resource is already gone — the outcome a delete wants."

    # sw.js caches EVERY same-origin 200 GET cache-first, forever — including
    # the `/feeds/*.ics` mirrors, so a webcal subscription froze at its first
    # SW-era fetch (TRUSK: no request reached nginx after 2026-09-29). Honour
    # `no-store`. Since 0.43.0 the cache is `calino:<scope>:v1` and `activate`
    # purges only legacy `calino-vN` caches at scope `/`; widen that to our old
    # `nostore-calino-vN` name too, so the pinned pre-0.43 copy is dropped
    # instead of lingering against the origin's storage quota.
    substituteInPlace public/sw.js \
      --replace-fail "/^calino-v\d+$/" "/^(nostore-)?calino-v\d+$/" \
      --replace-fail \
    "if (response.ok && response.status === 200 && response.type === 'basic') {" \
    "if (response.ok && response.status === 200 && response.type === 'basic' && !/no-store/i.test(response.headers.get('Cache-Control') || \"\")) {"
  '';

  env = {
    # Offline PWA. Upstream reads this as `import.meta.env.CALINO_ENABLE_SW`
    # (src/config.ts) and gates `navigator.serviceWorker.register('/sw.js')` on
    # it (src/main.tsx). The nginx vhost sends the Service-Worker-Allowed: /
    # header the SW needs to claim the whole origin.
    CALINO_ENABLE_SW = "true";
    # Read via process.env in vite.config.ts → __CALINO_SELF_HOSTED__. Drops the
    # onboarding modal's "load demo data" button, which would otherwise offer to
    # write sample events into a real calendar. Same value upstream's own
    # Dockerfile defaults to for self-hosting.
    CALINO_SELF_HOSTED = "true";
    # The repo ships a committed `.env` pinning this to https://calino.io. Vite's
    # loadEnv lets a real process env var win over .env for VITE_-prefixed keys,
    # so this override lands.
    VITE_SITE_URL = siteUrl;
    CI = "1";
    # tsc -b followed by rollup is the memory peak on a 3.9 GB Pi; cap the heap
    # so it leans on swap instead of being OOM-killed (same guard as
    # showmycards.nix / airtrail-nix).
    NODE_OPTIONS = "--max-old-space-size=3072";
    # Belt-and-braces: both install phases already run --ignore-scripts, so
    # @playwright/test's postinstall never fires.
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD = "1";
  };

  buildPhase = ''
    runHook preBuild
    # ⚠ DO NOT re-point HOME here. pnpmConfigHook exported it to a writable temp
    # dir and wrote `manage-package-manager-versions=false` into that .npmrc.
    # package.json declares `packageManager: pnpm@10.30.3`, so the moment that
    # setting is out of reach `pnpm run build` tries to fetch exactly that pnpm
    # from the registry and dies with ERR_PNPM_META_FETCH_FAIL in the
    # network-less sandbox. Re-asserted below from the PARENT dir — pnpm refuses
    # to read config inside a project whose `packageManager` it has not
    # satisfied — so this holds even if the hook's internals move.
    (cd .. && pnpm config set manage-package-manager-versions false)
    # NODE_ENV is exported HERE and not in `env`: @pnpm/config defaults its
    # `production` flag to NODE_ENV == "production", so setting it globally
    # would make pnpmConfigHook's `pnpm install` omit devDependencies — and
    # vite, tsc and every build plugin live in devDependencies. By buildPhase
    # the install is already done.
    export NODE_ENV=production
    # = node scripts/update-sample-events.mjs && tsc -b && vite build.
    # (The script rewrites public/sample-events.ics to the current month, so it
    # needs a writable source tree — which unpackPhase gives us.)
    pnpm run build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    # vite.config.ts declares two rollup inputs (index.html + headless.html, the
    # Android background-sync entry), so assert on the one nginx actually serves.
    if [ ! -f dist/index.html ]; then
      echo "calino: vite build produced no dist/index.html" >&2
      exit 1
    fi
    mkdir -p "$out/share/calino"
    cp -r dist "$out/share/calino/dist"
    runHook postInstall
  '';

  # Static assets only — there is no ELF here to patch or strip.
  dontFixup = true;

  meta = {
    description = "Browser-based CalDAV/CardDAV calendar client (static SPA)";
    homepage = "https://github.com/Ivan-Malinovski/calino";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
})
