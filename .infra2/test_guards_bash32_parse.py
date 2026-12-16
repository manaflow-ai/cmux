#!/usr/bin/env python3
"""cmux-guards runs cmux's bash 3.2 parse check on cmux/ before stable moves.

2026-12-12: cmux-infra#6414 put `wait -n 2>/dev/null || true` in cmux/scripts/ci/run-checks-concurrently.sh. cmux-guards
passed, stable and cmux's ci-infra/stable branch took it, and cmux's "scripts/ci parse under /bin/bash 3.2" job went red
on every pull request and on the base (macOS /bin/bash 3.2 has no `wait -n`). #6438 made the pool poll; this keeps the
next one out of stable: the guard step runs the same check-bash32-parse.sh --every, rooted at cmux/, and this test
proves that check refuses #6414's line and passes the polling pool that replaced it.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
CHECK = HERE / "scripts" / "ci" / "check-bash32-parse.sh"
WORKFLOW = HERE.parent / ".github" / "workflows" / "cmux-guards.yml"

WAIT_ANY = """#!/usr/bin/env bash
set -euo pipefail
pids=()
for i in 1 2 3; do sleep 0 & pids+=("$!"); done
while [ "${#pids[@]}" -ge 2 ]; do
  wait -n 2>/dev/null || true
  pids=("${pids[@]:1}")
done
"""

POLL = """#!/usr/bin/env bash
set -euo pipefail
pids=()
for i in 1 2 3; do sleep 0 & pids+=("$!"); done
while [ "${#pids[@]}" -ge 2 ]; do
  sleep 0.2
  alive=()
  for pid in "${pids[@]}"; do
    if kill -0 "$pid" 2>/dev/null; then alive+=("$pid"); else wait "$pid" 2>/dev/null || true; fi
  done
  pids=("${alive[@]+"${alive[@]}"}")
done
"""


def run_check(script: str) -> subprocess.CompletedProcess:
    tmp = Path(tempfile.mkdtemp())
    try:
        (tmp / "scripts" / "ci").mkdir(parents=True)
        (tmp / "scripts" / "ci" / "pool.sh").write_text(script)
        subprocess.run(["git", "init", "-q", str(tmp)], check=True)
        subprocess.run(["git", "-C", str(tmp), "add", "-A"], check=True)
        env = {**os.environ, "CMUX_PARSE_ROOT": str(tmp)}
        return subprocess.run(["bash", str(CHECK), "--every", "--no-parse"], capture_output=True, text=True,
                              env=env, timeout=120)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


class Bash32GateTests(unittest.TestCase):
    def test_the_check_refuses_wait_any(self) -> None:
        p = run_check(WAIT_ANY)
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("wait -n / -f / -p (bash 4.3)", p.stdout + p.stderr)

    def test_the_check_passes_the_polling_pool(self) -> None:
        p = run_check(POLL)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)

    def test_the_pool_itself_has_no_wait_any(self) -> None:
        pool = (HERE / "scripts" / "ci" / "run-checks-concurrently.sh").read_text()
        p = run_check(pool)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)

    def test_guards_run_the_check_on_cmux_before_stable_moves(self) -> None:
        text = WORKFLOW.read_text()
        job = text.split("\n  guard-shard:\n", 1)[1].split("\n  guards:\n", 1)[0]
        before_base = job.split("      - name: base copy of cmux/", 1)[0]
        step = re.search(r"      - name: Verify every cmux/ shell script parses under /bin/bash 3\.2[^\n]*\n"
                         r"        if: ([^\n]+)\n        run: \|\n((?:          [^\n]*\n)+)", before_base)
        self.assertIsNotNone(step, "cmux-guards.yml lost its bash 3.2 parse step")
        self.assertEqual(step.group(1), "${{ !cancelled() && matrix.shard == 1 }}")
        body = step.group(2)
        self.assertIn("infra/cmux/scripts/ci/build-bash32.sh", body)
        # cmux-infra is checked out at path: infra, so cache keys must hash infra/cmux/scripts/ci/build-bash32.sh
        # (without infra/, hashFiles() evaluates to empty string and never invalidates when build-bash32.sh changes).
        self.assertEqual(before_base.count("hashFiles('infra/cmux/scripts/ci/build-bash32.sh')"), 2)
        self.assertNotIn("hashFiles('cmux/scripts/ci/build-bash32.sh')", before_base)
        self.assertRegex(body, r"CMUX_PARSE_ROOT=infra/cmux infra/cmux/scripts/ci/check-bash32-parse\.sh --every\n")
        self.assertNotIn("--no-parse", body)
        self.assertNotIn("continue-on-error", step.group(0))
        self.assertIn("python3 -IB infra/cmux/test_guards_bash32_parse.py", before_base)
        # stable moves only after a cmux-guards push run passes every shard (the `guards` job needs guard-shard)
        self.assertRegex(text.split("\n  guards:\n", 1)[1], r"needs:[^\n]*guard-shard")


if __name__ == "__main__":
    unittest.main()
