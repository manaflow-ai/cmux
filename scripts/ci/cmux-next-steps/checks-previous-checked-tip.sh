#!/usr/bin/env bash
# cmux-next.yml checks: "Previous checked tip".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
if [[ "$GITHUB_EVENT_NAME" == workflow_dispatch && "$BASE_TIER" == true ]]; then
  echo "event=push" >> "$GITHUB_OUTPUT"
  before="$(python3 -I scripts/ci/cmux_next_base_tier.py previous --tip "$GITHUB_SHA" || true)"
  echo "before=$before" >> "$GITHUB_OUTPUT"
  echo "base tier checks: commits ${before:-(none read)}..$GITHUB_SHA" >> "$GITHUB_STEP_SUMMARY"
  # The newest earlier tip whose checks job passed: a slow-pool command whose inputs are unchanged since it
  # passes on the same inputs again (run-checks-concurrently.sh --affected; Leo, 2026-11-29: "de facto, im asking
  # for 99% fewer minutes of ci time, period."). The diff (guard_step_inputs.changed_paths, GREEN...HEAD) needs
  # the commits between, past the checkout's depth 2; anything unread leaves affected_base empty: every command runs.
  green="$(python3 -I scripts/ci/cmux_next_base_tier.py previous --green --tip "$GITHUB_SHA" || true)"
  if [[ "$green" =~ ^[0-9a-f]{40}$ ]]; then
    authorization="$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\n')"
    # Deepen only a shallow checkout: a full clone already holds the commits, and --deepen would make it shallow.
    if { [[ "$(git rev-parse --is-shallow-repository 2>/dev/null)" != true ]] \
        || bash scripts/ci/timeout.sh 90 git -c "http.extraHeader=Authorization: Basic $authorization" fetch --no-tags --quiet \
        --deepen=300 origin "$GITHUB_SHA" 2>/dev/null; } && git merge-base --is-ancestor "$green" HEAD 2>/dev/null; then
      echo "affected_base=$green" >> "$GITHUB_OUTPUT"
      echo "base tier checks: the slow pool skips commands whose inputs are unchanged since $green (its checks passed)" \
        >> "$GITHUB_STEP_SUMMARY"
    else
      echo "base tier checks: $green is not within reach of $GITHUB_SHA's history; every slow-pool command runs"
    fi
  fi
fi
