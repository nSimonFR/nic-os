# `pkgs/` — package definitions

Every derivation this repo builds itself lives here. A file in `pkgs/` answers
*how is this thing built*; the matching module under `hosts/rpi5/` or
`hosts/beast/` answers
*how is it run* (users, units, ports, secrets, Serve entries).

`showmycards` is the reference split: `pkgs/services/showmycards.nix` builds the Go
backend + SvelteKit frontend, `hosts/rpi5/life/showmycards.nix` is purely the service
module.

## Layout

Grouped by **domain**, not by host — a package that gains a second consumer
doesn't have to move, and related derivations sit together.

| folder | what goes in it |
|---|---|
| `agents/` | LLM and agent tooling — MCP servers, model lists, `rtk` |
| `cli/` | terminal tools installed into a user profile |
| `desktop/` | GUI apps and plugins (BeAsT) |
| `home-assistant/` | HA custom components and bridges |
| `rgb/` | OpenRGB / Hyperion / monitor lighting (BeAsT) |
| `services/` | daemons and web apps with a systemd unit behind them — including `nicos-scripts`, this repo's own Python (one package, a console script per unit) |
| `tobii/` | the Tobii Eye Tracker 5 stack — 8 interdependent derivations |

`tobii/` earns its own folder by being a *set*: `opentrack-sc` consumes
`tobii-stream-engine` and `npclient-shm-dll`, so they are wired together in
`hosts/beast/tobii-native.nix` rather than each standing alone.

If a new package doesn't clearly belong to one of these, `services/` is the
catch-all — but prefer adding a folder over stretching that one.

## The two ways a package reaches its consumer

**`callPackage` — one consumer.** The default. The service module says
`pkgs.callPackage ../pkgs/<domain>/<name>.nix { }` at its single use site. Nothing is
added to any host's `pkgs`.

**Overlay — two or more consumers.** `pkgs/overlay.nix` exposes the package as
`pkgs.<name>`, so every consumer resolves the same store path from one
evaluation. Applied by `hosts/rpi5/overlays.nix`, `hosts/beast/overlays.nix` and the
`homeConfigurations` in `flake.nix`, all via `outputs.overlays.nic-os`.

Move a package from the first form to the second the moment a second consumer
appears — that, not "is it important", is the rule.

## Platforms

The domain folders say nothing about which host builds a package, and there is
no per-system split: entries are lazy, so a package no host references costs
nothing. Several are single-platform in practice — `tobii/*`, `rgb/*` and
`desktop/graillon-free` are BeAsT (x86) only; `services/showmycards` is
built on the rpi5 (aarch64). Where upstream
declares it, that constraint is in the derivation's `meta.platforms`.

## Fixed-output names

Every fetcher here passes an explicit `name` containing the version, because an
FOD's store path is keyed on `(outputHash, name)` and `fetchFromGitHub` defaults
that name to the constant `"source"` — so a bumped `rev` beside a stale `hash`
silently reuses the old tree rather than failing. `sure-0.7.3` ran as v0.7.2 for
a day exactly this way.

```nix
src = fetchFromGitHub {
  name = "${pname}-${version}-source";   # ← without this, a stale hash is silent
  owner = "…";
  rev = "v${version}";
  hash = "sha256-…";
};
```

Renovate rewrites `version`, then `scripts/nix-fix-hashes.py --write` recomputes
the hashes in the same commit; the version in `name` is what makes a missed one fail.

## Source from a tag: a flake input (preferred)

A package built from a tagged GitHub source takes it from a `flake = false`
input instead of a `fetchFromGitHub`, and its version from the tag:

```nix
# flake.nix, "Package sources pinned by tag"
foo-src = {
  url = "github:OWNER/REPO/v1.2.3";
  flake = false;
};
```

```nix
# pkgs/<domain>/foo.nix
let
  pin = import ../pins.nix "foo-src";
in
buildGoModule {
  pname = "foo";
  inherit (pin) version src;   # "1.2.3", the locked tree
  vendorHash = "sha256-…";     # dependency hashes stay here
}
```

The tag is the only place the version is written, and `flake.lock` holds the
source hash: no `src.hash`, no `# renovate:` marker, no mirrored `version` to
forget (rtk was labelled 1.3.0 while its input still built v0.51.0). Renovate
bumps the tag ("flake input tags" manager) and its postUpgradeTask
(`scripts/nix-fix-hashes.py --write pkgs/pins.nix`) relocks that input and
recomputes the package's dependency hashes in the same commit. By hand: edit the
tag, then run that same command. `pins.nix` reads `flake.lock` rather than
taking `inputs`, so the file stays `callPackage <file> { }`, which the script
needs to build `goModules`, `npmDeps` or `pnpmDeps`. An npm sub-build (freereps'
`frontend`) goes in `passthru` for the same reason.

Not for release binaries (`fetchurl`), PyPI sdists or images: their hash is of
an artifact no flake input fetches, so they keep the marker below. Converting a
package changes its `src` store path, so it rebuilds once; check that the new
lock entry's `narHash` equals the old `hash` to prove the tree is the same.

## Tracking a pin with Renovate

Put a marker directly above the binding (any `*version`/`*Version`, or `rev`):

```nix
# renovate: datasource=github-releases depName=OWNER/REPO extractVersion=^v(?<version>.+)$
version = "1.2.3";
# renovate: datasource=git-refs depName=https://github.com/OWNER/REPO branch=main
rev = "<40-hex sha>";
```

Same rule under `hosts/`. A pin Renovate cannot follow says why instead:
`# no-renovate: <reason>`. The `hashes` check (`--coverage`) fails a file with
a pinned fetch and neither. The hash script must be able to recompute what sits
beside it — run `scripts/nix-fix-hashes.py <file>`; `ok` means Renovate PRs will
land with correct hashes. Shapes it reads: one `hash` per `fetchFromGitHub` /
`fetchurl` / `fetchPypi` (several fetchers per file are fine), per-platform
`hash = { linux_arm64 = "…"; }.${platform}` or an `assets.<system>.{asset,hash}`
table, `dockerTools.pullImage` per-arch `{ arch; imageDigest; hash; }`, and the
dependency stores it builds (`vendorHash`, `cargoHash`, `pnpmDeps`).

### What counts as version-bearing

- `"${pname}-${version}-source"` — the default; use it unless something prevents it.
- A literal version, where no `version` attr is in scope: `"xplane-sdk-411-source"`,
  `"openrgb-${version}-source"` after hoisting `version` into a `let`.
- For a plain file, keep the extension: `"${pname}-${version}.pkg.tar.zst"`.

`fetchurl` names itself after the URL's basename, which *often* carries the
version — don't rely on that. Name it explicitly like everything else.

### When adding `name` to an existing fetcher

Renaming a fixed-output derivation changes its store path, which forces a
re-fetch and re-verifies the declared hash against upstream. **Verify before you
commit**, or a hash that is already stale turns into a build failure someone else
has to diagnose:

```sh
# unpacked (fetchFromGitHub / fetchFromGitLab / fetchzip)
nix-prefetch-url --unpack "https://github.com/<owner>/<repo>/archive/<rev>.tar.gz"
nix hash to-sri --type sha256 <base32-from-above>

# flat file (fetchurl)
nix store prefetch-file --hash-type sha256 "<url>"
```

### Exceptions

A source that comes from a `flake = false` input (see "Source from a tag"
above, and `showmycards` on a rev) needs none of this: `flake.lock` pins it by
`narHash`, so there is no fetcher call and no hash for a bump to leave behind.

An upstream that genuinely has no versions (a file tracked off `master`, like the
Forgejo theme in `hosts/rpi5/platform/forgejo.nix`) cannot satisfy the rule. Say so in a
comment on the fetcher rather than leaving it looking like an oversight.

## Verifying a move

Moving a derivation should not change what gets built. The check is store-path
equality:

```sh
nix eval --raw '.#nixosConfigurations.rpi5.config.system.build.toplevel.drvPath'
nix eval --raw '.#nixosConfigurations.BeAsT.config.system.build.toplevel.drvPath'
```

Run before and after. Identical output = provably a no-op. If a path changes,
the move altered the build — most often by re-indenting an `''` string, since
Nix strips the *minimum* indentation across the whole string, so a block that
already contains a column-0 line (a heredoc body, say) is not safe to shift.
`pkgs/tobii/opentrack-sc.nix` carries a note where that applies.

On the rpi5, `earlyoom` will kill a full evaluation under memory pressure
("interrupted by the user"); retry rather than assume a failure.

## Not (yet) here

The nixos-raspberrypi bootloader chain in `hosts/rpi5/configuration.nix` — five
derivations that patch an *input flake's* source. It is the largest inline build
left and the one most likely to brick a boot if botched, so it is deliberately a
separate decision.
