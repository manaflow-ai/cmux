#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job restore-historical-notes).
set -e
printf '%s' "$PROVENANCE" > "$RUNNER_TEMP/restore-provenance.json"
python3 .publish-tooling/scripts/ci/nightly-notes-restore.py --provenance "$RUNNER_TEMP/restore-provenance.json"
