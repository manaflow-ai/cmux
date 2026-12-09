#!/usr/bin/env bash
# nightly.yml nightly-next-deltas: "Read the build's DMG from R2".
# RFD 0265 (GitHub Zero), NIGHTLY publish path cut (b): once nightly-next-one writes the feed, its DMG is
# on R2 (publish-next-download.sh). The deltas job reads it back from R2 and keeps it only when it matches
# the digest nightly-next-one tested (its deltas_dmg_sha256 output), so the deltas need no GitHub artifact.
# Any miss exits non-zero and leaves nothing behind: the step's actions/download-artifact fallback runs.
# Env: CHANNEL_DMG_PREFIX, NIGHTLY_BUILD, NIGHTLY_DMG_IMMUTABLE, DMG_SHA256, DELTA_INPUT,
# NIGHTLY_NEXT_R2_BUCKET, NIGHTLY_NEXT_R2_PREFIX, R2_ENDPOINT, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY,
# PUBLISH_TOOLING; R2_DOWNLOAD (test override for the downloader).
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
trap '[ "${kept:-}" = 1 ] || rm -f "$out" "$out.partial"' EXIT
download=(python3 "$PUBLISH_TOOLING/ci/upload-r2-object.py")
[ -z "${R2_DOWNLOAD:-}" ] || download=("$R2_DOWNLOAD")
# Bound the whole download, including retries. Stop its process group before the
# 10-minute Actions step timeout so the artifact fallback gets a clean step exit.
bash "$PUBLISH_TOOLING/ci/timeout.sh" --kill-after=5s 9m "${download[@]}" --endpoint-url "$R2_ENDPOINT" \
  --bucket "$NIGHTLY_NEXT_R2_BUCKET" --key "${NIGHTLY_NEXT_R2_PREFIX}${dmg}" --download-to "$out"
actual="$(shasum -a 256 "$out" | awk '{print $1}')"
[ "$actual" = "$DMG_SHA256" ] || { echo "$dmg ($actual) on R2 is not the tested DMG ($DMG_SHA256)" >&2; exit 1; }
kept=1
echo "$dmg ($actual) read from R2 and matches the tested digest: no GitHub artifact read"
