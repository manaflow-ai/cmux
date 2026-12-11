#!/usr/bin/env bash
# nightly.yml resolve-nightly-cmux-tui-client: "Choose the build commit". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail
build_sha="${SOURCE_COMMIT:-$TIP_SHA}"
[[ "$build_sha" =~ ^[0-9a-f]{40}$ ]] || { echo "error: no build commit" >&2; exit 1; }
# One machine-readable log line naming the commit this run builds and checks (its head_sha can be another: a resume
# builds its original run's commit). Readers of job logs (cmuxterm-hq base-red-watch) attribute the run's verdicts to it.
echo "built_sha=$build_sha tip_sha=$TIP_SHA"
{
  echo "build_sha=$build_sha"
  echo "build_short_sha=${build_sha:0:7}"
  echo "behind=${BEHIND:-0}"
  echo "behind_hours=${BEHIND_HOURS:-0}"
} >> "$GITHUB_OUTPUT"
already_published=false
if [[ "$SHOULD_PUBLISH" == true && "$FORCE_BUILD" != true ]]; then
  here="$(dirname "${BASH_SOURCE[0]}")"
  # The feeds can be current before the GitHub release marker appears. A commit that is an ancestor of the
  # published source counts too: it could only put older code over newer, a proven useless build (newest
  # wins; Leo, 2026-12-09: "we can always do it if it's proven useless builds"). No proof (a read failure) builds.
  why=""
  if [[ "$build_sha" == "$PUBLISHED_SHA" ]] ||
      { [[ -n "${NIGHTLY_FEEDS:-}" ]] &&
        why="$(bash "$here/../timeout.sh" 30 python3 "$here/../nightly_next_same_sha.py" --or-ancestor "$build_sha")"; }; then
    already_published=true
    if [[ "$why" == ancestor ]]; then
      echo "::notice title=Nightly already passed::the resolved build commit $build_sha is an ancestor of the published source; nothing to build (force=true rebuilds it)"
    else
      echo "::notice title=Nightly already published::the resolved build commit $build_sha is already published; nothing to build (force=true rebuilds it)"
    fi
  fi
fi
echo "already_published=$already_published" >> "$GITHUB_OUTPUT"
{
  echo "### Nightly build commit"
  if [[ -n "${TREE_FROM:-}" ]]; then
    read -r from from_behind from_hours < <(printf '%s\n' "$TREE_FROM")
    echo "- build commit (app): \`$build_sha\`; its cmux-tui tree is not published, so the cmux-tui daemon is the tree of the older commit \`$from\` ($from_behind commits and $from_hours h behind it)"
  else
    echo "- build commit (app and cmux-tui daemon): \`$build_sha\`"
  fi
  echo "- tip: \`$TIP_SHA\` (${BEHIND:-0} commits and ${BEHIND_HOURS:-0} h behind)"
  echo "- already published: $already_published"
} >> "$GITHUB_STEP_SUMMARY"
