#!/usr/bin/env bash
# nightly.yml nightly-next-deltas-prebuild: "Skip when the feed already offers this build's deltas".
# RFD 0217 (the signer only signs): the checks appcast-with-nearest-deltas.sh after-feed makes first, made here on
# the build pool, so the signer Mac is claimed only when there are deltas to sign. needed=false when a newer build
# is on the feed (or it is unreadable) or this build's item already offers deltas (the prebuild in
# nightly-next-one finished before the feed was written).
# Env: NIGHTLY_NEXT_FEED_BASE, NIGHTLY_APPCAST, NIGHTLY_BUILD, PUBLISH_TOOLING.
set -euo pipefail
check="$PUBLISH_TOOLING/ci/nightly_next_delta_check.py"
feed="${NIGHTLY_NEXT_FEED_BASE%/}/${NIGHTLY_APPCAST}"
needed=true
if ! python3 "$check" newest --feed-url "$feed" --build "$NIGHTLY_BUILD"; then
  echo "::notice::a newer build is on the feed (or it is unreadable); build $NIGHTLY_BUILD gets no nearest deltas"
  needed=false
elif python3 "$check" check --feed-url "$feed" --build "$NIGHTLY_BUILD" >/dev/null 2>&1; then
  echo "build $NIGHTLY_BUILD went out with its deltas; nothing to add after the feed"
  needed=false
fi
echo "needed=$needed" >> "$GITHUB_OUTPUT"
