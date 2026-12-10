#!/usr/bin/env python3
"""Exercise the published bench driver without compiling Rust."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "published-benches-linux.sh"
CARGO = """#!/usr/bin/env bash
set -eu
case "$*" in
  *'--test published_bench'*)
    echo 'test resume ... PUBLISHED-BENCH {"bench":"resume"}'
    echo 'PUBLISHED-BENCH {"bench":"soak-window"}'
    if [[ "$COMPLETE" == 1 ]]; then
      echo 'test fork ... PUBLISHED-BENCH {"bench":"fork"}'
      echo 'test soak ... PUBLISHED-BENCH {"bench":"soak"}'
    fi
    ;;
  *'--test transfer_cli'*)
    [[ "$*" == *'--exact move_matrix::a_claude_style_chat_moves_with_every_payload move_matrix::a_codex_style_chat_moves_with_every_payload move_matrix::a_hibernated_claude_style_chat_moves_and_resumes' ]]
    echo 'MATRIX claude moved green: 1.2ms {}'
    echo 'MATRIX codex moved green: 900µs {}'
    if [[ "$COMPLETE" == 1 ]]; then
      echo 'MATRIX claude moved green: 1.5ms {}'
    fi
    ;;
  *) exit 99 ;;
esac
"""


class PublishedBenchesTest(unittest.TestCase):
    def run_bench(self, parts, *, complete=True, platform="Linux"):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            commands = root / ".cargo/bin"
            commands.mkdir(parents=True)
            (root / "cmux-tui").mkdir()
            subprocess.run(["git", "init", "--quiet", "--template="], cwd=root, check=True)
            for name, contents in {
                "cargo": CARGO,
                "uname": f"#!/bin/sh\necho {platform}\n",
                "clang": "#!/bin/sh\nexit 0\n",
            }.items():
                path = commands / name
                path.write_text(contents, encoding="utf-8")
                path.chmod(0o755)
            env = dict(os.environ, HOME=folder, PATH=f"{commands}:{os.environ['PATH']}",
                       COMPLETE=str(int(complete)))
            return subprocess.run(["bash", str(SCRIPT), f"parts={parts}", "moves=2"],
                                  cwd=root, env=env, capture_output=True, text=True, check=False)

    def test_linux_suite_reports_only_the_timed_moves(self):
        run = self.run_bench("resume,fork,move,soak")
        self.assertEqual(run.returncode, 0, run.stderr)
        rows = {row["bench"]: row for row in json.loads(run.stdout.splitlines()[-1])["rows"]}
        self.assertEqual(set(rows), {"resume", "fork", "move", "soak-window", "soak"})
        self.assertEqual(rows["move"]["move_ms"]["n"], 6)
        self.assertEqual(rows["move"]["red"], 0)

    def test_missing_final_rows_fail_even_if_cargo_succeeds(self):
        run = self.run_bench("resume,fork,soak", complete=False)
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertIn("Missing benchmark rows: fork, soak", run.stderr)
        self.assertIn('"bench": "resume"', run.stdout.splitlines()[-1])

    def test_missing_timed_move_fails_even_if_cargo_succeeds(self):
        run = self.run_bench("move", complete=False)
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertIn("Expected 6 successful timed moves", run.stderr)

    def test_linux_only_parts_reject_mac_before_invoking_cargo(self):
        run = self.run_bench("resume,build", platform="Darwin")
        self.assertEqual(run.returncode, 2, run.stderr)
        self.assertIn("require a Linux worker", run.stderr)


if __name__ == "__main__":
    unittest.main()
