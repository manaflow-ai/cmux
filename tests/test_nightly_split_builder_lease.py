#!/usr/bin/env python3
"""Run the split builder's lease step with the helper shipped at the workflow commit."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
HELPER = "scripts/ci/nightly_build_state.py"

# The worker and clock are simulated. The script still owns the lock, deadline, state and job outputs.
DRIVER = """import importlib.util, os, sys
from unittest.mock import Mock
spec = importlib.util.spec_from_file_location("state", sys.argv[1])
state = importlib.util.module_from_spec(spec)
spec.loader.exec_module(state)
now = 1000
def sleep(seconds):
    global now
    now += seconds
state.time = Mock(wraps=state.time, time=lambda: now, sleep=sleep)
state.live_worker = lambda pid: now < int(os.environ["LIVE_UNTIL"])
state.worker_pid = lambda: 99
state.toolchain_identity = lambda: "Xcode fixture"
rc = state.main(sys.argv[1:])
print("waited", now - 1000)
sys.exit(rc)
"""


class SplitBuilderLease(unittest.TestCase):
    def test_live_holder_and_early_release(self):
        job = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]["nightly-next-build"]
        checkout = next(s["with"] for s in job["steps"] if s.get("with", {}).get("path") == ".publish-tooling")
        self.assertEqual(checkout["ref"], "${{ github.sha }}")
        self.assertIn("scripts", checkout["sparse-checkout"].splitlines())
        step = next(s for s in job["steps"] if s.get("id") == "release-derived-data")
        # ci-stable can replace the workspace copy before this test runs. The prebuild reads the Git copy.
        def shipped(path):
            return subprocess.check_output(["git", "show", "HEAD:" + path], cwd=ROOT, timeout=10)

        files = {p: shipped("scripts/ci/" + p) for p in (
            "clear-dirs.sh", "nightly-steps/app-start-release-derived-data-empty.sh", "nightly_build_state.py")}

        for release, wait in ((3600, 120), (60, 60)):
            with self.subTest(release=release), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                ci = root / "scripts/ci"
                (ci / "nightly-steps").mkdir(parents=True)
                for path in ("clear-dirs.sh", "nightly-steps/app-start-release-derived-data-empty.sh"):
                    (ci / path).write_bytes(files[path])
                    (ci / path).chmod(0o755)
                (root / HELPER).write_text('raise AssertionError("read the stale workspace helper")')
                tool = root / checkout["path"]
                (tool / HELPER).parent.mkdir(parents=True)
                (tool / HELPER).write_bytes(files["nightly_build_state.py"])
                (root / "python3").write_text(f"#!{sys.executable}\n" + DRIVER)
                (root / "python3").chmod(0o755)
                lease = root / "Library/Caches/cmux-nightly-next/one-job/build.lease"
                lease.parent.mkdir(parents=True)
                holder = {"tracking": "other", "worker": 42, "deadline": 4600, "run": "7"}
                lease.write_text(json.dumps(holder))
                env = dict(HOME=tmp, PATH=tmp + os.pathsep + os.environ["PATH"], GITHUB_WORKSPACE=tmp,
                           RUNNER_TRACKING_ID="mine", GITHUB_RUN_ID="8", GITHUB_JOB="nightly-next-build",
                           CMUX_NIGHTLY_KEEP_STATE=job["env"]["CMUX_NIGHTLY_KEEP_STATE"], DECIDE_TRACK="nightly-next",
                           PUBLISH_TOOLING=str(tool / "scripts"), LIVE_UNTIL=str(1000 + release), GITHUB_ENV=tmp + "/env")
                result = subprocess.run(["bash", "-ec", step["run"]], cwd=root, env=env,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"waited {wait}\n", result.stdout)
                owner = json.loads(lease.read_text())
                if release > wait:
                    self.assertEqual(owner, holder)
                    self.assertFalse((root / "env").exists())
                    self.assertTrue((root / "build-universal").is_dir())
                    self.assertFalse((root / "build-universal").is_symlink())
                else:
                    self.assertEqual(owner["tracking"], "mine")
                    self.assertEqual(owner["deadline"], 1000 + 60 * 60)
                    self.assertIn("CMUX_NIGHTLY_HOST_BUILD_ROOT=1", (root / "env").read_text())


if __name__ == "__main__":
    unittest.main()
