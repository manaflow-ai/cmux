#!/usr/bin/env bash
# web-bundle-matrix.yml, report job: the commit status `cmux-next/web-bundle-matrix` on the commit the matrix ran at.
# request-nightly-next.sh reads it (web_matrix_green): `failure` keeps the commit out of nightly-next.
# Env: GH_TOKEN (statuses: write), SHA, RESULT (success|failure), JOB FILE LINE, RUN_URL, GITHUB_REPOSITORY,
# POST_STATUS_BUDGET_S (the rate-limit wait's bound, scripts/ci/post_commit_status.py).
set -euo pipefail
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::bad sha '$SHA'"; exit 1; }
case "$RESULT" in
  success) state=success; desc="every web bundle builds on the merged tree" ;;
  failure) state=failure; desc="red in ${JOB:-?}: ${FILE:-?}:${LINE:-?}" ;;
  *) echo "no status for result '$RESULT'"; exit 0 ;;
esac
# A spent App rate limit is waited out within POST_STATUS_BUDGET_S; past it a success, which the train reads the same
# as no status, warns and turns nothing red (cmux run 48441054371), while a failure, the train's only refusal, stays red.
soft=()
[[ "$state" == success ]] && soft=(--soft-on-rate-limit)
python3 -I "$(dirname "$0")/post_commit_status.py" --repo "$GITHUB_REPOSITORY" --sha "$SHA" --state "$state" \
  --context "cmux-next/web-bundle-matrix" --description "${desc:0:140}" --target-url "$RUN_URL" ${soft[@]+"${soft[@]}"}
echo "cmux-next/web-bundle-matrix $state on ${SHA:0:12}" >> "$GITHUB_STEP_SUMMARY"
