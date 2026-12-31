"""The daemon-tests job declares its disk need to the host's disk guard before its build.

A pool host runs several runners on one disk. Its disk guard (cmuxterm-hq pool.sh DiskGuard) drains sibling
runners only by the needs the running jobs declare (~/.cmux-job-disk-need, written by scripts/ci/pool-disk-need.sh);
an undeclared job is charged 17 GiB. cmux-next-daemon-tests called the floor hook with 24 GiB and declared nothing,
so run 48350586001 (job 148470070119) passed its floor at 60 GiB free and died "No space left on device" mid-build,
and the acpmux channel stalled for a day with no daemon-tests marker.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"
JOB = "cmux-next-daemon-tests"
MIN_NEED_GIB = 40


def job_text(text: str, job: str) -> str:
    m = re.search(rf"^  {re.escape(job)}:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", text, re.M | re.S)
    if not m:
        raise AssertionError(f"job {job} not found in {WORKFLOW.name}")
    return m.group(1)


class DaemonTestsDeclareDiskNeed(unittest.TestCase):
    def setUp(self) -> None:
        self.job = job_text(WORKFLOW.read_text(), JOB)

    def test_declares_its_need(self) -> None:
        m = re.search(r"scripts/ci/pool-disk-need\.sh (\d+)", self.job)
        self.assertIsNotNone(m, f"{JOB} must declare its disk need with scripts/ci/pool-disk-need.sh")
        self.assertGreaterEqual(int(m.group(1)), MIN_NEED_GIB)

    def test_declares_before_the_build(self) -> None:
        declare = self.job.find("bash scripts/ci/pool-disk-need.sh")
        for later in ("run: scripts/ci/cmux-tui-test-target.sh restore", "uses: Swatinem/rust-cache",
                      "- name: cargo test"):
            at = self.job.find(later)
            self.assertGreater(at, declare, f"{later} must come after the disk-need declaration")

    def test_no_bare_hook_call(self) -> None:
        self.assertNotRegex(self.job, r"CMUX_DISK_JOB_BYTES=\S+ /opt/cmux-disk-floor\.sh",
                            "a bare floor-hook call cleans but declares nothing to the disk guard")


if __name__ == "__main__":
    unittest.main()
