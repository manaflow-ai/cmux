# 2026-12-12-publish-nightly-next-github

Above `set -euo pipefail` (job `publish-nightly-next-github`) in `.github/workflows/nightly.yml`.

The signer has already published this immutable object. The following
digest step still requires it to match the tested DMG before any writes.
