#!/usr/bin/env bash
# nightly.yml admit-nightly-next-source, "Reserve this Nightly build source and check its appcasts" (RFD 0021).
# Moved out of the workflow to keep nightly.yml under its size budget (tests/test_ci_workflow_file_size.py). It sits
# in cmux-owned .github/scripts, not the cmux-infra copy under scripts/ci, so it runs at github.sha as the inline
# block did. The step env: sets every input.
set -euo pipefail
same() { [[ "$FORCE_BUILD" != 'true' ]] && bash scripts/ci/timeout.sh 6 python3 scripts/ci/nightly_next_same_sha.py "$BUILD_SHA"; }
published() {
  echo "published=true" >> "$GITHUB_OUTPUT"
  python3 scripts/ci/nightly_next_signer_admission.py release || echo "::warning::Could not release the Nightly source reservation"
}
if same; then
  echo "::notice title=Nightly source admission::${BUILD_SHA:0:12} is already in the appcasts; no reservation wait"
  published
  exit 0
fi
# Why: docs/ci/nightly-workflow-notes/2026-12-10-a-forced-build-waits-its-turn-any-other-l6616.md
duplicate=''
[[ "$FORCE_BUILD" == 'true' ]] || duplicate='--exit-if-building'
# Why: docs/ci/nightly-workflow-notes/grep-q-exit-if-building-scripts-ci-nightly-next-.md
grep -q -- '--exit-if-building' scripts/ci/nightly_next_signer_admission.py || duplicate=''
python3 scripts/ci/nightly_next_signer_admission.py acquire --wait-seconds 21600 --public-owner-status ${duplicate:+"$duplicate"} &
acquire=$!
every=${ADMIT_PUBLISHED_EVERY_S:-300}
while kill -0 "$acquire" 2>/dev/null; do
  for ((i = 0; i < every; i++)); do kill -0 "$acquire" 2>/dev/null || break; sleep 1; done
  if kill -0 "$acquire" 2>/dev/null && same; then
    kill "$acquire" 2>/dev/null || true
    wait "$acquire" 2>/dev/null || true
    echo "::notice title=Nightly source admission::${BUILD_SHA:0:12} was published by the run that held its reservation; stopped waiting"
    published
    exit 0
  fi
done
rc=0
wait "$acquire" || rc=$?
if [[ "$rc" == 4 ]]; then
  echo "::notice::Another live run is building source $BUILD_SHA and publishes it; this run ends as a duplicate"
  echo "published=true" >> "$GITHUB_OUTPUT"
  exit 0
fi
[[ "$rc" == 0 ]] || exit "$rc"
if same; then
  published
else
  echo "attempt=$GITHUB_RUN_ATTEMPT" >> "$GITHUB_OUTPUT"
fi
