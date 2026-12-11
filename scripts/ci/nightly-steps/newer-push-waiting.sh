#!/usr/bin/env bash
# nightly.yml nightly-next-one: "Hand the Mac to a newer nightly-next push after the feed".
# After the feed and required uploads, skip this build's optional tail when nightly-next moved to another commit
# so the next build can take the signer sooner (docs/ci/nightly-workflow-notes.md#note-53).
# A single bounded Git read needs no API budget. An unknown read keeps the tail.
# Ask protocol v2 for branch refs only. The ls-remote name pattern is applied by the client after advertisement.
# Env: TIP_SHA, REPOSITORY; NIGHTLY_NEXT_REMOTE (test override).
set -euo pipefail
here="$(dirname "${BASH_SOURCE[0]}")"
head=""
ref=refs/heads/nightly-next
if refs="$(bash "$here/../timeout.sh" 30 git -c protocol.version=2 ls-remote --heads --refs \
  "${NIGHTLY_NEXT_REMOTE:-https://github.com/$REPOSITORY}" "$ref")"; then
  head="$(awk -v ref="$ref" '$2 == ref { print $1; exit }' < <(printf '%s\n' "$refs"))"
fi
if [[ "$head" =~ ^[0-9a-f]{40}$ && "$head" != "$TIP_SHA" ]]; then
  echo "NEWER_PUSH_WAITING=1" >> "$GITHUB_ENV"
  echo "::notice title=Train goes on::nightly-next moved from $TIP_SHA to $head; this build's feed is live, so its package, deltas and size report skip and the Mac goes to the newer push"
else
  echo "nightly-next is still ${head:-unknown} (this build: $TIP_SHA); the tail runs"
fi
