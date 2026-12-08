#!/usr/bin/env python3
"""A nightly-next run never builds a commit another run already published or is building.

517fad3d8 (2026-12-07): retry 47763973602 took the signer 3 s after push run 47762077688 published that commit
and built it again for 27 min. e32a221ab the same day: its push run took the signer 40 min after a retry
published it. Both the leave step (before the build) and the two retry dispatchers now read the other runs.
"""
from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/nightly_next_same_sha.py"
LEAVE = ROOT / "scripts/ci/nightly-steps/resolve-leave-build-slot.sh"
DISPATCHERS = [
    ROOT / "scripts/ci/nightly-steps/retry-ask-push-group.sh",
    ROOT / "scripts/ci/nightly-steps/slot-left-retry.sh",
]
spec = importlib.util.spec_from_file_location("same_sha", HELPER)
same = importlib.util.module_from_spec(spec)
spec.loader.exec_module(same)

SHA = "517fad3d85d79430445b424c1694a8c4c47ecc0a"
OWN, OTHER = 47763973602, 47762077688


def run(run_id, **kw):
    return {"id": run_id, "head_sha": SHA, "head_branch": "nightly-next", "status": "in_progress", **kw}


def one_job(*, appcast=None, after=None, status="in_progress"):
    steps = [{"name": same.LEAVE, "status": "completed", "conclusion": "success"}]
    if after is not None:
        steps.append({"name": "Point the signing steps at the build products", **after})
    if appcast is not None:
        steps.append({"name": same.APPCAST, **appcast})
    return {"name": "nightly-next-one", "status": status, "steps": steps}


PUBLISHED = one_job(appcast={"status": "completed", "conclusion": "success"}, status="completed",
                    after={"status": "completed", "conclusion": "success"})
BUILDING = one_job(after={"status": "in_progress", "conclusion": None})
LEFT = one_job(after={"status": "completed", "conclusion": "skipped"}, status="completed")
QUEUED_AT_SIGNER = {"name": "nightly-next-one", "status": "queued", "steps": []}


class SameShaHelperTest(unittest.TestCase):
    def find(self, runs, jobs, building=True):
        with patch.object(same, "api", side_effect=[{"workflow_runs": runs}] + [{"jobs": j} for j in jobs]):
            return same.find("o/r", SHA, str(OWN), building)

    def test_published_by_another_run(self):
        self.assertEqual(self.find([run(OWN), run(OTHER, status="completed")], [[PUBLISHED]]), f"published {OTHER}")

    def test_building_counts_only_when_asked(self):
        self.assertEqual(self.find([run(OTHER)], [[BUILDING]]), f"building {OTHER}")
        self.assertIsNone(self.find([run(OTHER)], [[BUILDING]], building=False))

    def test_left_queued_or_other_commit_is_not_a_holder(self):
        self.assertIsNone(self.find([run(OTHER)], [[LEFT]]))
        self.assertIsNone(self.find([run(OTHER)], [[QUEUED_AT_SIGNER]]))
        self.assertIsNone(self.find([run(OTHER, head_sha="b" * 40), run(OWN)], []))

    def test_failed_appcast_upload_is_not_published(self):
        failed = one_job(appcast={"status": "completed", "conclusion": "failure"}, status="completed",
                         after={"status": "completed", "conclusion": "success"})
        self.assertIsNone(self.find([run(OTHER, status="completed")], [[failed]]))

    def test_unread_github_keeps_the_build(self):
        with patch("sys.argv", [str(HELPER), "o/r", SHA, str(OWN), "--building"]), patch.object(
                same, "api", side_effect=subprocess.TimeoutExpired("gh", 10)):
            self.assertEqual(same.main(), 1)


def leave_step(other_job, **env_extra):
    """resolve-leave-build-slot.sh with nightly-next still at SHA, nothing newer on feat-cmux-next, and one other
    run at SHA whose nightly-next-one is `other_job`."""
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "runs.json").write_text(json.dumps({"workflow_runs": [run(OTHER)]}))
        (Path(tmp) / "jobs.json").write_text(json.dumps({"jobs": [other_job]}))
        fake = Path(tmp) / "gh"
        fake.write_text(f"""#!/bin/sh
case "$2" in
  */workflows/nightly.yml/runs*) cat {tmp}/runs.json ;;
  */runs/{OTHER}/jobs*) cat {tmp}/jobs.json ;;
  */heads/nightly-next) echo {SHA} ;;
  */heads/feat-cmux-next) echo {SHA} ;;
  *) exit 1 ;;
esac
""")
        fake.chmod(0o755)
        out, genv = Path(tmp) / "out", Path(tmp) / "env"
        env = {k: v for k, v in os.environ.items() if k not in ("LOOP_RETRY", "SUPERSEDE_SKIP", "IN_SLOT")}
        env.update(PATH=f"{tmp}:{os.environ['PATH']}", GITHUB_OUTPUT=str(out), GITHUB_ENV=str(genv), TIP_SHA=SHA,
                   REPOSITORY="o/r", GITHUB_RUN_ID=str(OWN), GITHUB_RUN_ATTEMPT="1")
        env.update(env_extra)
        subprocess.run(["bash", str(LEAVE)], env=env, check=True, capture_output=True, timeout=120)
        return out.read_text().strip(), genv.read_text() if genv.exists() else ""


class LeaveStepTest(unittest.TestCase):
    def test_retry_at_the_signer_leaves_a_published_commit(self):
        out, genv = leave_step(PUBLISHED, LOOP_RETRY="2", IN_SLOT="1")
        self.assertEqual(out, "superseded=true")
        self.assertIn("LEFT_SLOT=1", genv)

    def test_push_run_leaves_a_commit_a_retry_is_building(self):
        self.assertEqual(leave_step(BUILDING)[0], "superseded=true")

    def test_run_builds_when_the_other_run_left_or_waits(self):
        self.assertEqual(leave_step(LEFT, LOOP_RETRY="1")[0], "superseded=false")
        self.assertEqual(leave_step(QUEUED_AT_SIGNER)[0], "superseded=false")


class DispatcherTest(unittest.TestCase):
    def test_both_retry_dispatchers_check_the_commit_before_dispatch(self):
        for script in DISPATCHERS:
            with self.subTest(script=script.name):
                text = script.read_text()
                self.assertLess(text.index("nightly_next_same_sha.py"), text.index("gh workflow run nightly.yml"))


if __name__ == "__main__":
    unittest.main()
