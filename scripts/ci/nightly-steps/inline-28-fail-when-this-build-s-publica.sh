#!/usr/bin/env bash
# Moved from an inline run: block of .github/workflows/nightly.yml (job nightly-next-one).
set -e
# The R2 feed write refused this build only because the live feed already serves its source or a newer one
# (publish-upload-next-appcasts.sh sets NEXT_FEED_REFUSAL=superseded): a newer publication won, nothing failed.
# Leo, 2026-12-10: "the same-or-older feed refusal should end neutral, not red". Any other refusal stays red.
if [[ "${NEXT_FEED_REFUSAL:-}" == superseded && "$REASON" == "the R2 feed write refused this build" ]]; then
  echo "::notice title=Nothing to publish::build $NIGHTLY_BUILD ($BUILD_SHA): the live nightly-next feed already serves this source or a newer one"
  exit 0
fi
echo "::error title=Nothing published::build $NIGHTLY_BUILD ($BUILD_SHA) was not published: $REASON"
exit 1
