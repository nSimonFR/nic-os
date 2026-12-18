# t3code fork release

Builds the `nSimonFR-ai/t3code` `-issues.1` release for each t3code version that
Renovate bumps in `pkgs/agents/t3code.nix`; driven by
`.github/workflows/t3code-fork-release.yml`. The fork is upstream's release plus
the small changes in its `spec.md`; it carried the Issues stack up to 0.1.10 and
dropped it at 0.1.11, when upstream shipped Issues. The `-issues` suffix stayed
so the workflow (which the bot can't edit) needs no change.

| Script | Job |
| --- | --- |
| `merge-upstream.sh` | merge the release into the fork's `nicos/fork-X.Y.Z` branch, keeping the fork's `.github/workflows` and `spec.md` base |
| `assemble-linux.sh` | upstream's linux-arm64 archive with the fork's `t3` and `client/` |
| `repack-mac.mjs` | upstream's macOS app with the fork's server and client, re-signed ad hoc |
| `build-appimage.sh`, `repack-appimage.mjs` | upstream's x86_64 AppImage with the fork's server and client (beast's desktop app); built on the arm64 runner, no x86_64 needed |
| `asar-swap.mjs` | the asar swap both repacks share |
| `pin-hashes.py` | write the five asset hashes into `pkgs/agents/t3code*.nix` |

The Mac build keeps upstream's Electron main and preload processes: a fork change
there never ships, so the fork changes only the server and the web client.

A merge conflict beyond `pnpm-lock.yaml` (exit 10), or a failing typecheck or
persistence test, stops the run with a PR comment. Resolve it by hand on the fork
branch against its `spec.md`, publish the release, and re-run the workflow.
To ship a fork change before the next upstream release, push it to the version's
`nicos/fork-X.Y.Z` branch and bump `forkRelease` in `pkgs/agents/t3code.nix`: the
PR builds and pins `vX.Y.Z-issues.<forkRelease>`.
Approve that PR only after the workflow's `pin` commit: the fork release is not a
required check, and with the previous hashes Nix keeps the old build it already
has under the new URL (0.1.16-issues.2 merged and deployed that way).

When no macOS arm64 runner picks the `macOS app` job up (it is cancelled after
15 min queued), run it on the Mac: `gh run download <run> -n linux -D dl`, then
`VERSION=X.Y.Z build-mac.sh` and `release.sh` from a scratch directory with
`dl/T3-Code-X.Y.Z-arm64.zip` (upstream's, downloaded by build-mac.sh) removed,
and pin the hashes with `pin-hashes.py` in a follow-up PR.

## Resolving a conflicted bump by hand

Do it in a clone of the fork, then push the merged `nicos/fork-X.Y.Z` branch (a
merge commit of the previous fork branch and the upstream tag); the workflow sees
the tag already merged and goes on to stamp, gate and build.

1. `git checkout -B tmp-merge origin/<previous branch>`, `git merge --no-commit <tag>`.
2. Keep upstream for everything the spec does not list. Never `--theirs` a `package.json`: use `git merge-file --theirs` against the merge base instead, so only the version conflicts go to upstream.
3. `git rm -rf .github/workflows && git checkout origin/main -- .github/workflows`.
4. Gate it as `prepare.sh` does: `vp install`, `vp run check` (lint and type check since 0.1.16; use the repo's own `vp`, not a newer one), `vp test run src/persistence` in `apps/server`.
5. `git commit-tree` with both parents, push, re-run the workflow.
