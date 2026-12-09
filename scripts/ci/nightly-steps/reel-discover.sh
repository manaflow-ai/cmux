#!/usr/bin/env bash
# Use the same signed notes and privacy terms as publication. An unreadable
# listing fails this step, so a GitHub error never turns into a zero-clip report.
set -euo pipefail
python3 scripts/cmux-next/media/reel.py --build "$NIGHTLY_BUILD" --notes "notes/$NIGHTLY_BUILD.json" \
  --out "$RUNNER_TEMP/reel" --dry-run | tee "$RUNNER_TEMP/reel.log"
python3 - "$RUNNER_TEMP/reel/reel.json" >> "$GITHUB_OUTPUT" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as report:
    found = any(pr["clip"] != "no clip" for pr in json.load(report)["prs"])
print(f"found={str(found).lower()}")
PY
