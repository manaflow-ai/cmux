#!/bin/bash
# scratch: regenerate the action exports on Linux (with the catalog build fix) and keep the changed files
set -u
export RUNNER_TEMP="$(mktemp -d)"
git remote add origin https://github.com/manaflow-ai/cmux.git 2>/dev/null || true
scripts/cmux-next/regenerate-action-exports-linux.sh "$RUNNER_TEMP/actions"; r=$?
echo "REGENERATE exit=$r"
mkdir -p .artifact
git diff --stat -- plans/cmux-next
git diff -- plans/cmux-next > .artifact/exports.patch
for f in $(git diff --name-only -- plans/cmux-next); do mkdir -p ".artifact/$(dirname "$f")"; cp "$f" ".artifact/$f"; done
echo PATCH-BEGIN; cat .artifact/exports.patch; echo PATCH-END
exit $r
