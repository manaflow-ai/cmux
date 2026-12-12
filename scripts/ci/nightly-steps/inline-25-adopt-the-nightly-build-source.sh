#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job nightly-next-one).
set -e
# Rerunning failed jobs can reuse the successful admission job from an earlier attempt.
if [[ "$ADMITTED_ATTEMPT" != "$GITHUB_RUN_ATTEMPT" ]]; then
  python3 "$PUBLISH_TOOLING/ci/nightly_next_signer_admission.py" acquire --wait-seconds 0
fi
python3 "$PUBLISH_TOOLING/ci/nightly_next_signer_admission.py" adopt --job-id "$SIGNER_JOB_ID"
