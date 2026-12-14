#!/usr/bin/env bash
# nightly.yml nightly-next-deltas-prebuild: "Read the build's DMG from the feed".
# Once nightly-next-one writes the feed, its DMG is public on R2 at the feed's base, beside the earlier DMGs
# nightly_next_previous_dmgs.py reads with no token. The build pool reads it back the same way, with no R2
# credential, and keeps it only when it matches the digest nightly-next-one tested (deltas_dmg_sha256). Any
# miss exits non-zero and leaves nothing behind: the step's actions/download-artifact fallback runs.
# Env: CHANNEL_DMG_PREFIX, NIGHTLY_BUILD, NIGHTLY_DMG_IMMUTABLE, DMG_SHA256, DELTA_INPUT, NIGHTLY_NEXT_FEED_BASE.
set -euo pipefail
[[ "$NIGHTLY_BUILD" =~ ^[0-9]+$ && "$CHANNEL_DMG_PREFIX" =~ ^[A-Za-z0-9._-]+$ ]] \
  || { echo "invalid build '$NIGHTLY_BUILD' or prefix '$CHANNEL_DMG_PREFIX'" >&2; exit 1; }
dmg="${CHANNEL_DMG_PREFIX}-arm64-${NIGHTLY_BUILD}.dmg"
[ "$NIGHTLY_DMG_IMMUTABLE" = "$dmg" ] \
  || { echo "the deltas input '$NIGHTLY_DMG_IMMUTABLE' is not the published name $dmg" >&2; exit 1; }
[[ "${DMG_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] \
  || { echo "no tested digest for $dmg; the GitHub artifact is the fallback" >&2; exit 1; }
[ -d "$DELTA_INPUT" ] || { echo "no input directory $DELTA_INPUT" >&2; exit 1; }
out="$DELTA_INPUT/$dmg"
trap '[ "${kept:-}" = 1 ] || rm -f "$out"' EXIT
curl -fsSL --max-time 540 --retry 3 --retry-all-errors -A "cmux-delta-prebuild/1" \
  -o "$out" "${NIGHTLY_NEXT_FEED_BASE%/}/$dmg"
actual="$(shasum -a 256 "$out" | awk '{print $1}')"
[ "$actual" = "$DMG_SHA256" ] || { echo "$dmg ($actual) on the feed is not the tested DMG ($DMG_SHA256)" >&2; exit 1; }
kept=1
echo "$dmg ($actual) read from the feed and matches the tested digest"
