#!/usr/bin/env bash
# Pass or fail: a tagged DEV build is live from launch (docs/cmux-next/live-code.md, "On by default in DEV").
# Builds reload.sh --tag uets-live --launch, saves an AppKit view (Home) and a SwiftUI view (the Todo page)
# twice each, and passes when every save showed on screen with the app keeping its process, workspaces and
# tabs. A functional check, not a timing: scripts/measure/ui-edit-to-see.sh is the measurement.
# The display is recorded into OUT/video.
#   scripts/cmux-next/tests/live-code-dev.test.sh OUT
#   cmux-ci run --class exclusive --display --script scripts/cmux-next/tests/live-code-dev.test.sh \
#     --ref SHA --arg OUT --artifact OUT
set -euo pipefail
out="${1:?usage: live-code-dev.test.sh OUT}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
rc=0
bash "$here/scripts/measure/ui-edit-to-see.sh" "$out" --rounds 2 --before-rounds 0 || rc=$?
python3 - "$out/result.json" "$rc" <<'PY'
import json, sys
path, rc = sys.argv[1], int(sys.argv[2])
try:
    after = json.load(open(path)).get("after") or {}
except (OSError, ValueError) as e:
    sys.exit(f"live-code-dev: FAIL: no result ({e}); ui-edit-to-see exited {rc}")
problems = []
if after.get("error"):
    problems.append(after["error"])
if not after.get("watcher"):
    problems.append("the live watcher did not start on the launched DEV build")
rows = after.get("rounds") or []
if len(rows) < 4:
    problems.append(f"{len(rows)} of 4 saves ran")
for row in rows:
    if row.get("save_to_see_s") is None:
        problems.append(f"{row[view]} save to {row[color]} never showed on screen")
for key, kept in (after.get("state_kept") or {"state_kept": False}).items():
    if not kept:
        problems.append(f"{key} is false: the app did not keep its state")
if problems:
    sys.exit("live-code-dev: FAIL:\n  " + "\n  ".join(problems))
print(f"live-code-dev: PASS: {len(rows)} saves (AppKit and SwiftUI) showed in place, state kept")
PY
