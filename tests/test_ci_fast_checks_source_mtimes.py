#!/usr/bin/env python3
"""fast-checks.yml's "Record source mtimes for cargo" writes its record on a runner that has no cache dir yet.

The record lives under $RUNNER_TEMP/fast-checks-cache, which nothing creates on a fresh GitHub-hosted runner when
the command never built into it: run 49220843286 (2026-12-14) ended the step on
"FileNotFoundError: ... fast-checks-cache/source-mtimes.part", so the next run restored no mtime. The step makes
the record's directory before it writes.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "fast-checks.yml"


def record_script() -> str:
    steps = (yaml.safe_load(WORKFLOW.read_text(encoding="utf-8")) or {})["jobs"]["checks"]["steps"]
    run = next(step["run"] for step in steps if step.get("name") == "Record source mtimes for cargo")
    return run.split("python3 - <<'PY'\n", 1)[1].split("\nPY", 1)[0]


class RecordSourceMtimesTests(unittest.TestCase):
    def test_the_record_is_written_when_its_cache_dir_does_not_exist_yet(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            repo, runner_temp = Path(temp, "repo"), Path(temp, "runner-temp")
            repo.mkdir()
            runner_temp.mkdir()
            git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"]
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            (repo / "a.txt").write_text("a\n")
            subprocess.run([*git, "-C", str(repo), "add", "a.txt"], check=True)
            subprocess.run([*git, "-C", str(repo), "commit", "-q", "-m", "a"], check=True)
            record = runner_temp / "fast-checks-cache" / "source-mtimes.json"
            env = {k: v for k, v in os.environ.items() if k != "CARGO_TARGET_DIR"}
            env.update({"MTIME_RECORD": str(record), "RUNNER_TEMP": str(runner_temp)})
            result = subprocess.run([sys.executable, "-c", record_script()], cwd=repo, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("a.txt", json.loads(record.read_text())["files"])


if __name__ == "__main__":
    unittest.main()
