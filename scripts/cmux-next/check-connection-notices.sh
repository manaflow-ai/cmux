#!/usr/bin/env bash
# The connection-notices check, as cmux-next.yml's checks job runs it (one line there: the workflow file is
# near GitHub's size limit; its own tests run from their own line there). ROOT is the checkout; the ratchet compares with the base tip HEAD^1.
# Why: docs/ci/cmux-next-workflow-notes.md#note-464
set -euo pipefail
root="${1:?usage: check-connection-notices.sh ROOT}"
here="$(cd "$(dirname "$0")" && pwd)"
# Run the non-blocking input-block report (Leo, 2026-11-24) and the blocking connection-state check in one pass
# sharing the file-read cache.
python3 -I "$here/check-connection-notices.py" --root "$root" --with-input-block --base HEAD^1
