#!/usr/bin/env bash
# cmux-next.yml generated-verdict: "Read the generated files verdict of the shared build".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
superseded_push() {  # scripts/ci/needs_verdict.py SUPERSEDED_RULE, copied verbatim (tests/test_needs_verdict.py)
  local what=$1 head bound=()
  [[ "${GITHUB_EVENT_NAME:-}" == push && -n "${GITHUB_SHA:-}" && -n "${GITHUB_REF:-}" ]] || return 1
  if command -v timeout >/dev/null; then bound=(timeout 20); fi  # a Mac runner may have none
  head="$(${bound[@]+"${bound[@]}"} git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=15 ls-remote \
    "${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}.git" "$GITHUB_REF" 2>/dev/null \
    | awk 'NR==1{print $1}')" || head=""
  [[ -n "$head" && "$head" != "$GITHUB_SHA" ]] || return 1
  echo "::notice title=$what: superseded::not judged at $GITHUB_SHA: a newer push ($head) replaced its waiting job, and that push's run carries the verdict"
}
case "$VERDICT" in
  fresh)
    echo "Generated cmux-next files are fresh ($HOST checked them on its package build)." | tee -a "$GITHUB_STEP_SUMMARY" ;;
  autofixed)
    echo "::notice title=cmux-next generated files (autofixed)::Generated cmux-next files are stale only from this pull request's own changes: the PR autofix regenerates them and pushes them as a commit, whose run checks them strictly ($HOST's step summary)." ;;
  stale)
    echo "::error::Generated cmux-next files are stale. $HOST's step summary says how to regenerate them; its cmux-next-generated-patch artifact holds the regenerated files."
    exit 1 ;;
  catalog)
    echo "::error::The action catalog checks fail on $HOST with fresh exports too: a catalog failure, not stale files. Regenerating changes nothing; $HOST's step \"Check generated action catalog, surfaces and inventory\" names the failing test."
    exit 1 ;;
  *)
    if [[ $HOST_RESULT == cancelled ]] && superseded_push "generated files"; then exit 0; fi
    echo "::error::$HOST ($HOST_RESULT) gave no generated files verdict: its package build failed or it stopped before the checks. Fix or re-run $HOST."
    exit 1 ;;
esac
