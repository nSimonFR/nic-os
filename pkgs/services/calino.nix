# Calino — browser-based CalDAV/CardDAV calendar client
# (github.com/Ivan-Malinovski/calino, MIT).
#
# There is NO backend here. Calino is a React 19 + Vite 8 SPA that speaks
# CalDAV/CardDAV straight from the browser: credentials live in localStorage,
# the event cache is Dexie/IndexedDB. So this derivation is a `vite build` whose
# only output is a directory of static files — nothing to run, nothing to keep
# resident, nothing to back up. hosts/rpi5/knowledge/calino.nix points an nginx vhost at
# `$out/share/calino/dist` and re-proxies Nextcloud's DAV endpoint under the same
# origin (SabreDAV has no CORS knob, and upstream's answer is a whole extra
# CORS-proxy container).
#
# ⚠ TWO FOD HASHES. `src.hash` and `pnpmDeps.hash` are content hashes of fetched
#   inputs, so both move on a version bump. Renovate can bump `version` but
#   CANNOT recompute either one (see reference_renovate_nix_pins) — such a PR is
#   a notification, not a buildable change. Set the changed one to lib.fakeHash,
#   build once, paste the reported `got: sha256-…`. `src` fails first;
#   `pnpmDeps` only surfaces once `src` is right.
#
# ⚠ pnpm VERSION SKEW. package.json declares `packageManager: pnpm@10.30.3`;
#   we build with pnpm_10_latest (10.34.x; 26.05's pnpm_10 is a CVE-flagged
#   10.34.0 compat pin). lockfileVersion 9.0 reads on any 10.x, and the
#   fetcher, the config hook and buildPhase each disable
#   `manage-package-manager-versions` so the declaration is never enforced —
#   without that, pnpm tries to fetch 10.30.3 from the registry and the sandbox
#   has no network. That skew is the first thing to suspect if a phase breaks.
{
  lib,
  stdenv,
  fetchFromGitHub,
  nodejs_24,
  pnpm_10_latest,
  # The public origin Calino is served at, baked into index.html at build time
  # (canonical link, OG/Twitter cards, JSON-LD). MUST NOT end in a slash — the
  # template interpolates `%VITE_SITE_URL%/`. hosts/rpi5/knowledge/calino.nix passes the
  # publicUrl derived from the port it declares.
  siteUrl ? "http://localhost",
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "calino";
  # renovate: datasource=github-releases depName=Ivan-Malinovski/calino extractVersion=^v(?<version>.+)$
  version = "0.43.0";

  src = fetchFromGitHub {
    owner = "Ivan-Malinovski";
    repo = "calino";
    tag = "v${finalAttrs.version}";
    # An FOD's store path is keyed on (outputHash, name) — NOT on what it
    # fetched — and fetchFromGitHub defaults name="source". Without a
    # version-bearing name, bumping `version` while forgetting the hash silently
    # re-serves the OLD tree under the new version number. See
    # known_issue_nix_fod_hash_desync; that trap shipped sure-0.7.3 as v0.7.2.
    name = "calino-${finalAttrs.version}-source";
    hash = "sha256-eSU57MOdgWCU1j94nX50owqi8W5egErWl8XsZxOGxas=";
  };

  pnpmDeps = pnpm_10_latest.fetchDeps {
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
    hash = "sha256-PbpI4aq2uSJSLM1O5ypoJ/GZdJIPXgEJybGuuYq/Xuw=";
  };

  nativeBuildInputs = [
    nodejs_24
    pnpm_10_latest
    pnpm_10_latest.configHook
  ];

  # ⚠ THE `envPrefix` PATCH IS GONE — upstream fixed it. Through 0.30.0
  #   vite.config.ts never set `envPrefix`, so Vite's `VITE_` default dropped
  #   the CALINO_* knobs src/config.ts reads off import.meta.env and
  #   CALINO_ENABLE_SW=true still baked `enableServiceWorker:!1` (PWA silently
  #   off). As of this version vite.config.ts declares
  #   `envPrefix: ['VITE_', 'CALINO_GITHUB_REPO', 'CALINO_CONTACT_EMAIL',
  #   'CALINO_ENABLE_SW']`, which covers the one knob we set. Keeping the old
  #   --replace-fail would now fail the build on an anchor upstream rewrote.
  #   Still worth re-verifying after a bump the cheap way: grep the built
  #   bundle for `enableServiceWorker:` — `!0` is on, `!1` is off.
  #
  # ⚠ THE DELETE PATCH STAYS. A conditional DELETE of an object that is already
  #   gone answers 412, not 404, on sabre-based servers (Nextcloud, Baikal) —
  #   "An If-Match header was specified and the resource did not exist".
  #   CalDAVClient.deleteEvent always sends If-Match (it hands tsdav the etag),
  #   and assertResponseOk's `tolerateGone` forgives only 404/410, so that
  #   branch is unreachable here and the throw surfaces as a failed delete.
  #   Measured against this very deployment: DELETE without If-Match → 404,
  #   DELETE with If-Match → 412. Net effect is that any event whose local copy
  #   outlives the server object becomes PERMANENTLY undeletable from the UI —
  #   every retry re-412s. Upstream has now fixed two DIFFERENT 412s — issue
  #   #110's proxy-prefixed resource URL, and issue #163's stale-etag replay,
  #   which is what 0.33.5 carries (PR #169, ours) — but `tolerateGone` still
  #   lists only 404/410, so this hole is open. Re-verified at 0.33.6.
  #
  #   412 has two causes and only one is benign, so this does NOT simply widen
  #   the tolerate list: it probes first. No etag (404/410 on HEAD) means the
  #   object is gone and the delete already happened; a live object means a
  #   concurrent edit invalidated our etag, which is a real conflict that must
  #   keep throwing. `proxyFetch` + `authHeader` are the same pair fetchEtag
  #   uses for its own out-of-band PROPFIND, and a network error deliberately
  #   does NOT absolve the 412 — only a definitive "not there" does.
  #
  #   Anchored on the comment line rather than the assert call, so the insert
  #   lands before it. Upstream fix pending; drop this once released.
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
