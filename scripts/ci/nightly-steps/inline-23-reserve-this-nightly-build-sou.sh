#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job admit-nightly-next-source).
set -e
set -euo pipefail
# A forced build waits its turn; any other run whose source another live run is building is a
# duplicate: that run publishes this source, so this one ends now instead of holding a runner and
# the feed alarm until it can find the source published. published=true skips the build and retry.
# A plain string, not an array: bash 3.2 (a macOS runner's /bin/bash) treats an empty array as unbound under set -u.
duplicate=''
[[ "$FORCE_BUILD" == 'true' ]] || duplicate='--exit-if-building'
# The script's copy comes from cmux-infra by pin bump; until that copy has the flag, wait as before.
grep -q -- '--exit-if-building' scripts/ci/nightly_next_signer_admission.py || duplicate=''
rc=0
python3 scripts/ci/nightly_next_signer_admission.py acquire --wait-seconds 21600 --public-owner-status ${duplicate:+"$duplicate"} || rc=$?
if [[ "$rc" == 4 ]]; then
  echo "::notice::Another live run is building source $BUILD_SHA and publishes it; this run ends as a duplicate"
  echo "published=true" >> "$GITHUB_OUTPUT"
  exit 0
fi
[[ "$rc" == 0 ]] || exit "$rc"
if [[ "$FORCE_BUILD" != 'true' ]] && bash scripts/ci/timeout.sh 6 python3 scripts/ci/nightly_next_same_sha.py "$BUILD_SHA"; then
  echo "published=true" >> "$GITHUB_OUTPUT"
  python3 scripts/ci/nightly_next_signer_admission.py release || echo "::warning::Could not release the Nightly source reservation"
else
  echo "attempt=$GITHUB_RUN_ATTEMPT" >> "$GITHUB_OUTPUT"
fi

