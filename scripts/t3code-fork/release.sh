#!/usr/bin/env bash
# Publish the fork release from dl/ (both builds' artifacts).
# Needs VERSION TAG SHA BRANCH FORK and GH_TOKEN.
set -euo pipefail

rm dl/server-dist.tar.gz
(cd dl && sha256sum ./* | sed 's| \./| |' >SHA256SUMS)
cat >notes.md <<NOTES
Personal build for nic-os. Not an official release.

Built on \`$BRANCH\` (\`${SHA:0:10}\`): upstream \`$VERSION\` + the fork changes in \`spec.md\`, by .github/workflows/t3code-fork-release.yml in nSimonFR/nic-os.
The Mac app and the x86_64 AppImage are upstream's with the fork's server swapped in; the Mac app has an ad hoc signature.
The fork adds no migrations; back up \`statev2.sqlite\` before a version bump anyway, upstream's migrations can't be rolled back.
NOTES
gh release create "$TAG" dl/* --repo "$FORK" --target "$SHA" --prerelease \
  --title "$TAG" --notes-file notes.md
