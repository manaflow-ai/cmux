#!/usr/bin/env bash
# cmux-next.yml fast-tier-cargo: record a whole-job replay hit.
# The normal fast-tier receipt is written by fast-tier.py. A replay bypasses that
# process, so leave the same receipt artifact with the hit timing and skipped work.
set -euo pipefail

repo="${GITHUB_WORKSPACE:-$PWD}"
cd "$repo"
out="${RUNNER_TEMP:?}/cmux-next-fast-tier-cargo.json"
started="${REPLAY_STARTED_AT:-$(date +%s.%N)}"

python3 -I - "$out" "$started" "${RUN_URL:-}" "${SHA:-}" "${KEY:-}" <<'PY'
import json
import os
import re
import sys
import time
from pathlib import Path

out, started, run_url, source_sha, key = sys.argv[1:]
try:
    started_time = float(started)
    elapsed = max(0.0, time.time() - started_time)
except ValueError:
    started_time = time.time()
    elapsed = 0.0
registry = Path("scripts/cmux-next/fast-tier.json")
entries = json.loads(registry.read_text(encoding="utf-8"))["entries"]
skipped_entries = [entry for entry in entries if entry.get("kind") in {"cargo", "script"}]
source_run_id = ""
match = re.search(r"/runs/(\d+)(?:/|$)", run_url)
if match:
    source_run_id = match.group(1)
payload = {
    "schema": "cmux-next-fast-tier-receipt.v1",
    "status": "pass",
    "kinds": ["cargo", "script"],
    "started_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(started_time)),
    "total_seconds": round(elapsed, 3),
    "build_seconds": 0.0,
    "builds": [],
    "entries": [],
    "cache": {"job": {"key": key, "exact_hit": True}},
    "replay": {
        "hit": True,
        "source_run_url": run_url,
        "source_run_id": source_run_id,
        "source_sha": source_sha,
        "seconds": round(elapsed, 3),
    },
    "skipped_jobs": 1,
    "skipped_job_names": ["cmux-next fast tier (cargo)"],
    "skipped_entries": len(skipped_entries),
    "github": {
        name: value
        for name in ("GITHUB_EVENT_NAME", "GITHUB_SHA", "GITHUB_REF", "GITHUB_RUN_ID", "GITHUB_JOB", "RUNNER_NAME")
        if (value := os.environ.get(name))
    },
}
Path(out).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(f"Replay hit in {elapsed:.3f}s: skipped 1 job and {len(skipped_entries)} cargo/script entries")
PY

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  python3 -I - "$out" "$GITHUB_STEP_SUMMARY" <<'PY'
import json
import sys
from pathlib import Path

receipt = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
with Path(sys.argv[2]).open("a", encoding="utf-8") as summary:
    summary.write(
        f"Replay hit in {receipt['total_seconds']:.3f}s: skipped "
        f"{receipt['skipped_jobs']} job and {receipt['skipped_entries']} cargo/script entries.\n"
    )
PY
fi
