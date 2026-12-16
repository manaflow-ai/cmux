#!/usr/bin/env bash
# nightly.yml: sign the app bundle (moved out of the workflow, 480,000-byte guard).
set -e
if [ -z "$APPLE_SIGNING_IDENTITY" ]; then
  echo "Missing APPLE_SIGNING_IDENTITY secret" >&2
  exit 1
fi
s=scripts/ci/nightly-steps/sign-fetch-published-chromium.sh
if [ -f "$s" ]; then bash "$s" join "$RUNNER_TEMP/cef-reuse"; fi
CMUX_SIGN_MODE=all ./scripts/sign-cmux-bundle.sh \
  "$CHANNEL_APP_PATH" \
  "$CHANNEL_ENTITLEMENTS" \
  "$APPLE_SIGNING_IDENTITY"
