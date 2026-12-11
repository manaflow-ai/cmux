#!/usr/bin/env bash
# nightly-next-prebuild: publish the packed app to the CI-cache R2 bucket, or say why it cannot.
# Why: docs/ci/nightly-workflow-notes/2026-12-11-prebuild-publishes-r2.md
# The CI_CACHE_R2_* secrets live only in the ci-cache-writer environment; the prebuild jobs run in ci-routing-agent,
# where all three expand empty (run 48805536335 published to https://.r2.cloudflarestorage.com and failed the build
# before the GitHub artifact and the direct LAN seed ran). With none of them, the step warns and leaves the hand-off
# to those next steps. With only some, or no bucket, it fails here naming what is missing.
set -euo pipefail
missing=()
[ -n "${AWS_ACCESS_KEY_ID:-}" ] || missing+=(CI_CACHE_R2_ACCESS_KEY_ID)
[ -n "${AWS_SECRET_ACCESS_KEY:-}" ] || missing+=(CI_CACHE_R2_SECRET_ACCESS_KEY)
[ -n "${CI_CACHE_R2_ACCOUNT_ID:-}" ] || missing+=(CI_CACHE_R2_ACCOUNT_ID)
if [ "${#missing[@]}" -eq 3 ]; then
  msg="this job's environment has no CI_CACHE_R2_* secrets; the hand-off goes by the GitHub artifact and the direct LAN seed only"
  echo "::warning title=nightly prebuild R2 publish skipped::$msg"
  [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "nightly prebuild R2 publish skipped: $msg" >> "$GITHUB_STEP_SUMMARY"
  exit 0
fi
[ -n "${CI_CACHE_R2_BUCKET:-}" ] || missing+=(vars.CI_CACHE_R2_BUCKET)
if [ "${#missing[@]}" -gt 0 ]; then
  echo "::error title=nightly prebuild R2 publish::empty: ${missing[*]}; the R2 credentials are only partly configured"
  exit 1
fi
export CI_CACHE_R2_ENDPOINT="https://${CI_CACHE_R2_ACCOUNT_ID}.r2.cloudflarestorage.com"
exec python3 scripts/ci/nightly_prebuild.py publish
