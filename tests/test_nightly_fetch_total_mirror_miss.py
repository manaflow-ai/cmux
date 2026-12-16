"""scripts/ci/nightly_fetch_total.py counts the jobs whose runner had no ready cmux mirror, never the echoed source.

cmux run 46290813752 (2026-11-29): the continuation's preflight printed "no ready cmux mirror on this host" and
fetched from github.com. The counter now names that runner class beside the fetch total.
"""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/nightly_fetch_total.py"
ECHO = "\x1b[36;1m"


class MirrorMiss(unittest.TestCase):
    def run_logs(self, logs: dict[str, str]) -> list[str]:
        with tempfile.TemporaryDirectory() as d:
            for name, text in logs.items():
                (Path(d) / f"{name}.log").write_text(text)
            p = subprocess.run([sys.executable, "-I", str(SCRIPT), "--logs", d], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(p.returncode, 0, p.stderr)
        return p.stdout.splitlines()

    def test_a_job_that_printed_it_counts_and_its_echoed_source_does_not(self):
        out = self.run_logs({
            "preflight": f'T {ECHO}  echo "no ready cmux mirror on this host"\nT no ready cmux mirror on this host\n'
                         "T From https://github.com/manaflow-ai/cmux\n",
            "build": f'T {ECHO}  echo "no ready cmux mirror on this host"\nT cmux-git-mirror: decision=added\n',
        })
        self.assertIn("  1  preflight  (no ready cmux mirror)", out)
        self.assertIn("  0  build", out)
        self.assertEqual(out[-2], "jobs on a runner with no ready cmux mirror this run: 1")
        self.assertEqual(out[-1], "github.com git fetches this run: 1")


if __name__ == "__main__":
    unittest.main()
