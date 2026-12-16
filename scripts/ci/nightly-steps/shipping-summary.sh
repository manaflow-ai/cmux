#!/usr/bin/env bash
# nightly-shipping-summary: one line per attempt saying whether it shipped, from the job outputs in env.
# Moved from nightly.yml to keep the workflow under its byte budget (tests/test_nightly_publish_gates.py runs it).
set -euo pipefail
verdict='Shipping check incomplete'
detail="\`publish-nightly\` result: \`$PUBLISH_RESULT\`."
if [[ "$PUBLISH_RESULT" == success && "$PUBLISH_ATTEMPT" == "$GITHUB_RUN_ATTEMPT" ]]; then
  if [[ "$PUBLISH_REFUSED" == true ]]; then
    verdict='Publication was refused'
    detail="$REFUSAL_REASON"
  elif [[ "$ALREADY_PUBLISHED" == true ]]; then
    verdict='No-op for shipping'
    detail='The build was already published.'
  elif [[ "$SHOULD_PUBLISH" != true ]]; then
    verdict='Build only'
    detail='`publish-nightly` collected branch artifacts.'
  elif [[ "$TRACK" == nightly-next && ( "$FEED_WRITTEN" != true || "$FEED_CHECK" != success ) ]]; then
    detail='`publish-nightly` succeeded. The feed write or public readback is unconfirmed.'
  elif [[ "$TRACK" != nightly-next && "$TAG_STATUS" != updated && "$TAG_STATUS" != stale ]]; then
    detail='`publish-nightly` succeeded. The channel publication marker is unconfirmed.'
  else
    verdict='Green for shipping'
    detail='`publish-nightly` succeeded in this attempt. Check the live appcast for what shipped.'
  fi
elif [[ "$PUBLISH_RESULT" == success ]]; then
  detail='The successful `publish-nightly` result belongs to a different or unknown attempt.'
elif [[ "$PUBLISH_RESULT" == skipped && "$PREREQUISITE_FAILED" == false ]]; then
  if [[ "$ONE_JOB_FEED_WRITTEN" == true ]]; then
    detail='`publish-nightly` was skipped.'
  elif [[ "$BUILD_SUCCEEDED" == true ]]; then
    verdict='Build only'
    detail='Build succeeded. `publish-nightly` was skipped.'
  elif [[ "$PROMOTION" == true ]]; then
    verdict='No-op for shipping'
    detail='Promotion moves the ref and a separate run builds and publishes.'
  elif [[ "$DECIDE_RESULT" == success ]]; then
    verdict='No-op for shipping'
    detail="${DECISION_REASON:-\`publish-nightly\` was skipped. See the job results for this run.}"
  fi
elif [[ "$PUBLISH_RESULT" == failure ]]; then
  verdict='Shipping check failed'
fi
{
  printf '### %s (attempt %s)\n\n%s\n' "$verdict" "$GITHUB_RUN_ATTEMPT" "$detail"
  if [[ "$ONE_JOB_FEED_WRITTEN" == true ]]; then
    printf '\n`nightly-next-one` reports a feed write in this attempt. Check the live appcast for what shipped.\n'
  fi
} >> "$GITHUB_STEP_SUMMARY"
