#!/usr/bin/env bash
# nightly.yml decide: "Shadow the app-input digest". Computes scripts/ci/app_input_digest.py for the
# candidate and for the last published nightly-next commit, and reports app_input_digest and would_reuse (true when
# the two match, so a build would add nothing). Adds no GitHub API call (git protocol only), and never fails the
# job: every error ends in would_reuse=unknown and exit 0.
# skip_unchanged=true (the decide job then reports should_build=false and should_publish=false) only when the
# repository variable NIGHTLY_SKIP_UNCHANGED_APP is "on", would_reuse is exactly true, the run is not forced and
# not a manual dispatch. Off by default (clean-sheet CI RFD 0217, step 3).
# Clean-sheet CI RFD: hq#26225. The nightly-speed recorder (scripts/ci/nightly_speed.py) reads run outputs and
# step summaries after the fact, so the values go to both GITHUB_OUTPUT and GITHUB_STEP_SUMMARY.
#
# Time: decide waits on this step, so the whole script shares one budget (SHADOW_DIGEST_BUDGET_S, default 90 s),
# kept under the step's timeout-minutes (tests/test_ci_shadow_digest_budget.py). Each call gets the time left.
# Run 48389567317 (2026-12-09) spent the full 5 min here: decide's checkout is sparse and blobless, so the digest's
# `git cat-file --batch` fetched each CI blob it read on demand, one round trip per blob, for two commits. The
# missing CI blobs of both commits now come in one fetch first.
set -uo pipefail
head_sha="${HEAD_SHA:-}"
published="${PUBLISHED_SHA:-}"
budget="${SHADOW_DIGEST_BUDGET_S:-90}"
deadline=$((SECONDS + budget))
digest=unknown
reuse=unknown
published_digest=
exec 3>&2  # bounded() logs here, past the callers' 2>/dev/null

# bounded CAP CMD...: CMD under scripts/ci/timeout.sh, for CAP seconds or the time left, whichever is less.
bounded() {
  local cap=$1 left=$((deadline - SECONDS))
  shift
  (( left < cap )) && cap=$left
  if (( cap <= 0 )); then
    echo "shadow digest: no time left for: $*" >&3
    return 124
  fi
  local start=$SECONDS rc=0
  bash scripts/ci/timeout.sh "$cap" "$@" || rc=$?
  echo "shadow digest: ${1:-} ${2:-} took $((SECONDS - start)) s (bound $cap s, rc $rc)" >&3
  return "$rc"
}

# The CI-side blobs (.github/, scripts/ci/: what the digest reads) of the given commits that this checkout lacks.
# Check only the wanted blob OIDs with `git cat-file --batch-check` (O(CI blobs), ~50 ms) instead of
# `git rev-list --objects --missing=print` which walks the entire commit history (~24-36 s on a full mirror).
missing_ci_blobs() {
  local want
  want="$(for rev in "$@"; do git ls-tree -r "$rev" -- .github scripts/ci 2>/dev/null | awk '$2 == "blob" {print $3}'; done | sort -u)"
  [[ -n "$want" ]] || return 0
  printf '%s\n' "$want" \
    | GIT_NO_LAZY_FETCH=1 git cat-file --batch-check='%(objectname) %(objecttype)' 2>/dev/null \
    | awk '$2 == "missing" {print $1}'
}

if [[ -n "$head_sha" ]]; then
  # Share one digest only for the exact same immutable commit. A failed
  # calculation must leave reuse unknown even when both SHAs match.
  same_commit=false
  if [[ "$head_sha" =~ ^[0-9a-f]{40}$ && "$head_sha" == "$published" ]]; then
    same_commit=true
  fi
  revs=("$head_sha")
  if [[ -n "$published" ]] && ! GIT_NO_LAZY_FETCH=1 git cat-file -e "$published^{commit}" 2>/dev/null; then
    # --depth=1 only in a checkout that is already shallow (tests/test_ci_no_shallow_dev_fetch.py).
    depth=()
    [[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" == true ]] && depth=(--depth=1)
    bounded 30 git fetch --no-recurse-submodules --no-tags --quiet ${depth[@]+"${depth[@]}"} --filter=blob:none origin "$published" >/dev/null 2>&1 || true
  fi
  [[ -n "$published" && "$same_commit" == false ]] && revs+=("$published")
  # One batched fetch of the blobs the digest reads, the way git's own on-demand fetch asks for them.
  blobs="$(missing_ci_blobs "${revs[@]}")"
  if [[ -n "$blobs" ]]; then
    echo "shadow digest: fetching $(wc -l < <(printf '%s\n' "$blobs") | tr -d ' ') missing CI blobs in one go" >&2
    printf '%s\n' "$blobs" | bounded 40 git -c fetch.negotiationAlgorithm=noop fetch --quiet --no-tags --no-write-fetch-head --no-recurse-submodules --filter=blob:none origin --stdin >/dev/null 2>&1 || true
  fi
  if [[ -n "$published" && "$same_commit" == false ]]; then
    # Compute candidate and last-published digests concurrently under the shared budget.
    work_dir="$(mktemp -d "${RUNNER_TEMP:-/tmp}/shadow-digest.XXXXXX")"
    trap 'rm -rf "$work_dir"' EXIT
    (bounded 60 python3 scripts/ci/app_input_digest.py --ref "$head_sha" >"$work_dir/head" 2>/dev/null) &
    pid_head=$!
    (bounded 60 python3 scripts/ci/app_input_digest.py --ref "$published" >"$work_dir/pub" 2>/dev/null) &
    pid_pub=$!
    wait "$pid_head" && digest="$(cat "$work_dir/head")" || digest=unknown
    [[ -n "$digest" ]] || digest=unknown
    wait "$pid_pub" && published_digest="$(cat "$work_dir/pub")" || published_digest=
  else
    digest="$(bounded 60 python3 scripts/ci/app_input_digest.py --ref "$head_sha" 2>/dev/null)" || digest=unknown
    [[ -n "$digest" ]] || digest=unknown
    if [[ "$same_commit" == true && "$digest" =~ ^[0-9a-f]{64}$ ]]; then
      published_digest="$digest"
    fi
  fi
  if [[ "$digest" != unknown && -n "$published_digest" ]]; then
    if [[ "$digest" == "$published_digest" ]]; then reuse=true; else reuse=false; fi
  fi
fi
# app_input_digest_sha: the commit the digest was computed for (empty when there is no digest), so the publish's
# build manifest compares the published commit with it instead of reading the tip (test_nightly_cmux_tui_resolve.py).
digest_sha=
[[ "$digest" != unknown ]] && digest_sha="$head_sha"
skip=false
if [[ "${SKIP_UNCHANGED_APP:-}" == on && "$reuse" == true && "${FORCE:-}" != true && "${EVENT_NAME:-}" != workflow_dispatch ]]; then
  skip=true
fi
{
  echo "app_input_digest=$digest"
  echo "app_input_digest_sha=$digest_sha"
  echo "would_reuse=$reuse"
  echo "skip_unchanged=$skip"
} >> "${GITHUB_OUTPUT:-/dev/null}"
{
  echo "### App input digest"
  echo "- candidate \`${head_sha:0:12}\`: \`$digest\`"
  echo "- last published \`${published:0:12}\`: \`${published_digest:-unknown}\`"
  echo "- would_reuse: \`$reuse\`"
  echo "- skip_unchanged (no build, no publish): \`$skip\`"
  echo "- took $SECONDS s of a $budget s budget"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
# One log receipt before the build, even if later steps fail or skip.
# Keep unvalidated values out of JSON. This record never controls the job.
if [[ "${GITHUB_REF:-}" == refs/heads/nightly-next && "$head_sha" =~ ^[0-9a-f]{40}$ ]]; then
  identity=
  if [[ "${GITHUB_RUN_ID:-}" =~ ^[1-9][0-9]{0,19}$ && "${GITHUB_RUN_ATTEMPT:-}" =~ ^[1-9][0-9]{0,8}$ ]]; then
    printf -v identity '"run_id":"%s","run_attempt":%s,' "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT"
  fi
  # Each job can load a different overlay. Record its reported revision only in the observation.
  if [[ "${CI_INFRA_SHA:-}" =~ ^[0-9a-f]{40}$ ]]; then
    printf -v identity '%s"ci_infra_sha":"%s",' "$identity" "$CI_INFRA_SHA"
  fi
  prior=null
  requested=null
  previous=null
  next=resolve_inputs
  [[ "$published" =~ ^[0-9a-f]{40}$ ]] && prior="\"$published\""
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] && requested="\"$digest\""
  [[ "$published_digest" =~ ^[0-9a-f]{64}$ ]] && previous="\"$published_digest\""
  if [[ "$requested" != null ]]; then
    next=locate_head_artifact
    if [[ "$prior" != null && "$requested" == "$previous" ]]; then
      next=check_published_artifact
    fi
  fi
  printf 'nightly-input-plan: {"schema":1,"mode":"observe",%s"head":"%s","app_input_digest":%s,"published_sha":%s,"published_digest":%s,"next":"%s","skip_unchanged":%s}\n' \
    "$identity" "$head_sha" "$requested" "$prior" "$previous" "$next" "$skip"
fi
echo "app_input_digest=$digest would_reuse=$reuse skip_unchanged=$skip (${SECONDS} s)"
exit 0
