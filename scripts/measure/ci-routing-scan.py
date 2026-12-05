#!/usr/bin/env python3
"""Time a CI routing guard in concurrent Python processes.

Run both revisions on one fleet worker with the same number of test processes.

    cmux-ci run --os linux --class light --measurement \
      --script scripts/measure/ci-routing-scan.py \
      --ab BASE,HEAD --runs 3 --arg fork --arg 4 --timeout 300
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCAN_COMMANDS = {
    "fork": ["tests/test_ci_fork_runner_routing.py"],
    "build-inputs": ["tests/test_cmux_next_route.py", "PullRequestTiers.test_no_app_input_is_named_by_a_build_input"],
}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("scan", choices=SCAN_COMMANDS)
    parser.add_argument("copies", type=int, choices=range(1, 9), default=4, nargs="?")
    args = parser.parse_args()
    command = [sys.executable, *SCAN_COMMANDS[args.scan]]
    started = time.monotonic()
    with ThreadPoolExecutor(max_workers=args.copies) as pool:
        runs = [pool.submit(subprocess.run, command, cwd=ROOT, check=True) for _ in range(args.copies)]
        for run in runs:
            run.result()
    print(json.dumps({"scan": args.scan, "copies": args.copies, "seconds": time.monotonic() - started}))


if __name__ == "__main__":
    main()
