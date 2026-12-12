#!/usr/bin/env python3
"""fast-checks.yml "Record source mtimes for cargo": concurrent writers and a missing cache dir.

Runs the step's own Python (read from the workflow) in a scratch git repo: with no fast-checks-cache directory
(no cache restored), and as eight writers at once on one record. Every writer must exit 0, leave no temp file,
and leave one whole JSON record that "Restore source mtimes for cargo" can read.
"""

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "fast-checks.yml"


def step_python(name: str) -> str:
    text = WORKFLOW.read_text()
    start = text.index(f"- name: {name}\n")
    body = text[start:]
    match = re.search(r"python3 - <<'PY'\n(.*?)\n *PY\n", body, flags=re.S)
    assert match, f"{name}: no python3 heredoc"
    lines = match.group(1).splitlines()
    indent = min(len(l) - len(l.lstrip()) for l in lines if l.strip())
    return "\n".join(l[indent:] for l in lines) + "\n"


class RecordWriters(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.repo = base / "repo"
        self.repo.mkdir()
        subprocess.run(["git", "init", "-q"], cwd=self.repo, check=True)
        for i in range(50):
            (self.repo / f"f{i}.rs").write_text(f"// {i}\n")
        subprocess.run(["git", "add", "-A"], cwd=self.repo, check=True)
        subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "x"],
            cwd=self.repo, check=True,
        )
        self.runner_temp = base / "runner-temp"
        self.runner_temp.mkdir()
        self.record = self.runner_temp / "fast-checks-cache" / "source-mtimes.json"
        self.env = {
            **os.environ,
            "MTIME_RECORD": str(self.record),
            "RUNNER_TEMP": str(self.runner_temp),
            "CARGO_TARGET_DIR": str(self.runner_temp / "fast-checks-cache" / "target"),
        }

    def tearDown(self):
        self.tmp.cleanup()

    def run_step(self, name):
        return subprocess.run(
            [sys.executable, "-"], input=step_python(name), text=True,
            cwd=self.repo, env=self.env, capture_output=True,
        )

    def assert_one_whole_record(self):
        leftovers = [p.name for p in self.record.parent.iterdir() if p.name != self.record.name]
        self.assertEqual(leftovers, [], "a writer left its temp file behind")
        data = json.loads(self.record.read_text())
        self.assertEqual(len(data["files"]), 50)

    def test_a_missing_cache_dir_is_made(self):
        self.assertFalse(self.record.parent.exists())
        done = self.run_step("Record source mtimes for cargo")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assert_one_whole_record()

    def test_eight_writers_at_once_leave_one_whole_record(self):
        for _ in range(3):
            with ThreadPoolExecutor(8) as pool:
                results = list(pool.map(lambda _: self.run_step("Record source mtimes for cargo"), range(8)))
            for done in results:
                self.assertEqual(done.returncode, 0, done.stderr)
            self.assert_one_whole_record()

    def test_the_reader_tolerates_a_missing_record(self):
        done = self.run_step("Restore source mtimes for cargo")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("restoring no mtime", done.stdout)


if __name__ == "__main__":
    unittest.main()
