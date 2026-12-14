#!/usr/bin/env bash
# nightly.yml refresh-test-compilation-cache: "Collect resolved Swift packages". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
#
# The step's notes, moved from nightly.yml:
# canonical-resolve copies the workspace to the canonical root and
# resolves there, so the workspace copy is still exactly what was
# restored. Save what the resolve wrote, or a fallback restore of an
# older layout is saved again under the current key.
set -euo pipefail
resolved="$CMUX_CI_CANONICAL_ROOT/src/.ci-source-packages"
test -d "$resolved/.package-cache"
# A clone, not a copy, when both trees sit on one APFS volume (Leo, 2026-12-09: "an APFS clone / we should do this a
# lot more than we have"): one clonefile(2) of the tree, then cp -c per file, then the rsync it always was.
rm -rf .ci-source-packages
if python3 "$(dirname "${BASH_SOURCE[0]}")/../apfs_clone.py" "$resolved" .ci-source-packages; then
  echo "refresh-test-collect-swift-packages: cloned $resolved"
elif cp -cpR "$resolved" .ci-source-packages 2>/dev/null; then
  echo "refresh-test-collect-swift-packages: cloned file by file"
else
  rm -rf .ci-source-packages
  mkdir -p .ci-source-packages
  rsync -a --delete "$resolved/" .ci-source-packages/
fi
