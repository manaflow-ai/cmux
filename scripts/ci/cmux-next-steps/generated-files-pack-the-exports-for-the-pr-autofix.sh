#!/usr/bin/env bash
# cmux-next.yml generated-files: "Pack the exports for the PR autofix".
# Moved out of the workflow to keep cmux-next.yml under its size budget (tests/test_ci_workflow_file_size.py);
# the step's env: still sets every input, and the step runs it with `bash -e` as GitHub's default `bash -e {0}`
# ran the inline block.
set -euo pipefail
# Why: note-544
base="$RUNNER_TEMP/pr-autofix-base"
rm -rf "$base" && mkdir -p "$base"
git archive HEAD^1 scripts/cmux-next | tar -x -C "$base"
pack="$base/scripts/cmux-next/base-autofix-exports-pack.sh"
if ! grep -q -- '--pr' "$pack"; then echo "the base's pack script makes no PR pack yet"; exit 0; fi
if git log -1 --format=%B HEAD^2 | grep -q '^Autofix-Run: '; then echo "an autofix head: the PR autofix wants no exports"; exit 0; fi
areas="$(git diff --no-renames --name-only HEAD^1 HEAD | "$base/scripts/cmux-next/autofix-areas.sh")"
if ! grep -qE '^(actions|settings)=true$' < <(printf '%s\n' "$areas"); then
  echo "no action or settings inputs changed: the PR autofix wants no exports"
  exit 0
fi
"$pack" "$RUNNER_TEMP/pr-exports" --pr | tee -a "$GITHUB_OUTPUT"
