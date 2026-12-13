#!/usr/bin/env bash
# nightly.yml, nightly-next-one: acquire the signer admission (moved out of the workflow, 480,000-byte guard).
set -euo pipefail
ci=.nightly-signing-control/scripts/ci  # Why: run-attempt ownership spans the split publisher without adoption by this job
python3 "$ci/nightly_next_signer_admission.py" acquire --public-owner-status --wait-seconds 0
# A successful earlier admission can be reused by Re-run failed jobs.
if [[ "$ADMITTED_ATTEMPT" != "$GITHUB_RUN_ATTEMPT" && "$FORCE_BUILD" != 'true' ]] &&
    bash "$ci/timeout.sh" 6 python3 "$ci/nightly_next_same_sha.py" "$BUILD_SHA"; then
  echo "LEFT_SLOT=1" >> "$GITHUB_ENV"
  echo "published=true" >> "$GITHUB_OUTPUT"
  python3 "$ci/nightly_next_signer_admission.py" release || echo "::warning::Could not release the Nightly source reservation"
fi
