#!/usr/bin/env bash
# nightly.yml nightly-next-deltas-prebuild: "Build the deltas without the key", on the build pool.
# RFD 0217 (the signer only signs): appcast-with-nearest-deltas.sh prebuild (no key) fetches the nearest earlier
# DMGs and runs BinaryDelta into the handoff directory, beside this build's DMG. The step's output `deltas`
# counts what it built; with none there is nothing to sign and the signer job does not run. The handoff
# ($RUNNER_TEMP/nightly-next-deltas-handoff: the DMG, prebuilt/bases, prebuilt/deltas and prebuilt/done) is the
# artifact nightly-next-deltas signs from (deltas-sign-handoff.sh).
# Env: the job's (appcast-with-nearest-deltas.sh's inputs), RUNNER_TEMP, GITHUB_OUTPUT. Runs in the build ref's checkout.
set -euo pipefail
handoff="$RUNNER_TEMP/nightly-next-deltas-handoff"
rm -rf "$handoff"
mkdir -p "$handoff"
NIGHTLY_NEXT_PREBUILT="$handoff/prebuilt" bash scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh prebuild
cp "$NIGHTLY_DMG_IMMUTABLE" "$handoff/"
deltas="$(find "$handoff/prebuilt/deltas" -maxdepth 1 -name '*.delta' -type f | wc -l | tr -d ' ')"
echo "deltas=$deltas" >> "$GITHUB_OUTPUT"
echo "prebuild: $deltas delta(s) handed to the signer"
