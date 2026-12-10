#!/usr/bin/env bash
# RFD 0021 (What a NEXT nightly waits on, Option 4: bounded queues). The reservation is per source, so the run it
# waits on is building this same commit, and once that run publishes, waiting has no purpose. Run 48146752548
# (2026-12-08) waited 72 min (19:54 to 21:06Z) on such a reservation, under the 6 h bound, and only then found its
# commit already published and skipped. So this checks the appcasts first, and again every ADMIT_PUBLISHED_EVERY_S
# while it waits, and stops the wait as soon as they carry this commit. The 6 h bound stays for an owner that
# fails, so that a retry still takes the source over. Detector: tests/test_nightly_admission_stops_when_published.py.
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
# A forced build waits its turn; any other run whose source another live run is building is a
# duplicate: that run publishes this source, so this one ends now instead of holding a runner and
# the feed alarm until it can find the source published. published=true skips the build and retry.
# A plain string, not an array: bash 3.2 (a macOS runner's /bin/bash) treats an empty array as unbound under set -u.
duplicate=''
[[ "$FORCE_BUILD" == 'true' ]] || duplicate='--exit-if-building'
# The script's copy comes from cmux-infra by pin bump; until that copy has the flag, wait as before.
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
