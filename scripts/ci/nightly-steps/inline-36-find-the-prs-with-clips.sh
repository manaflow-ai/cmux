#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job publish-nightly-reel).
set -e
# Only skip publication after reading the signed notes and a complete clip listing.
# If the quick lookup fails, the existing publisher can retry discovery.
set -euo pipefail
counts=$(python3 scripts/cmux-next/media/reel.py --build "$NIGHTLY_BUILD" \
  --notes "notes/$NIGHTLY_BUILD.json" --clip-count)
python3 - "$counts" <<'PY'
import json
import os
import sys

report = json.loads(sys.argv[1])
count = report["with_clips"]
line = f"{report['pull_requests']} pull requests, {count} with clips"
print(line)
with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
    print(f"found={str(bool(count)).lower()}", file=output)
with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
    print(line, file=summary)
PY
