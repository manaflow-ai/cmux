"""The launch smoke has room for two full attempts, a host fault is not a red check, and a crash is.

On 2026-12-11 the nightly-next launch smoke went red on main (run 48786933999, job 149990795704): attempt 1
copied the app (about 2 min), waited 90 s for Home and exited 1; attempt 2 was killed when the 8-minute
"Launch the app from a fresh home" step timed out. The verdict step then read the attempts as cannot-run
("could not be smoked here; nothing is rolled back"), the design's no-op, but the step timeout had already
failed the job. Meanwhile a real crash verdict only wrote an ::error and left the job green.

The class this closes:
- the launch step's bound covers two full attempts, and the job's bound covers checkout, download and launch;
- the launch step cannot fail the job by itself (continue-on-error): the verdict step decides;
- cannot-run surfaces as an infra-fault warning, never a red check;
- crash, a real product failure, fails the job after it records the verdict output the rollback reads.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SMOKE = ROOT / ".github" / "workflows" / "nightly-next-launch-smoke.yml"

# One attempt, measured on run 48786933999: mount and copy the app ~2.5 min, Home wait 90 s
# (fresh_home_launch_smoke.py --startup-timeout), stay-up 30 s, teardown. Six minutes each keeps margin.
ATTEMPT_MINUTES = 6
ATTEMPTS = 2


def job_block(text: str, name: str) -> str:
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if line == f"  {name}:":
            block = [line]
            for nxt in lines[i + 1 :]:
                if nxt.startswith("  ") and not nxt.startswith("   ") and nxt.strip() and not nxt.lstrip().startswith("#"):
                    break
                block.append(nxt)
            return "\n".join(block)
    raise AssertionError(f"no job named {name!r}")


def step_block(text: str, name: str) -> str:
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if line.strip() == f"- name: {name}":
            indent = len(line) - len(line.lstrip())
            block = [line]
            for nxt in lines[i + 1 :]:
                stripped = nxt.lstrip()
                if stripped and len(nxt) - len(stripped) <= indent:
                    break
                block.append(nxt)
            return "\n".join(block)
    raise AssertionError(f"no step named {name!r}")


def minutes(block: str) -> int:
    found = re.search(r"\n\s+timeout-minutes: (\d+)\n", block + "\n")
    if not found:
        raise AssertionError(f"no timeout-minutes in:\n{block[:200]}")
    return int(found.group(1))


def case_arm(record: str, verdict: str) -> str:
    found = re.search(rf"\n\s+{re.escape(verdict)}\)(.*?);;", record, re.S)
    if not found:
        raise AssertionError(f"no case arm for {verdict!r}")
    return found.group(1)


class LaunchSmokeHostFaultNotRed(unittest.TestCase):
    def setUp(self) -> None:
        self.text = SMOKE.read_text()
        self.smoke = job_block(self.text, "smoke")
        self.launch = step_block(self.smoke, "Launch the app from a fresh home")
        self.record = step_block(self.smoke, "Record the verdict")

    def test_launch_step_has_room_for_two_full_attempts(self) -> None:
        self.assertIn("for attempt in 1 2", self.launch)
        self.assertGreaterEqual(minutes(self.launch), ATTEMPTS * ATTEMPT_MINUTES)

    def test_job_bound_covers_checkout_download_launch_and_verdict(self) -> None:
        job_minutes = int(re.search(r"\n    timeout-minutes: (\d+)\n", self.smoke).group(1))
        checkout = step_block(self.smoke, "Check out the workspace (host git mirror)")
        download = step_block(self.smoke, "Download the feed's DMG")
        needed = minutes(checkout) + minutes(download) + minutes(self.launch) + 3
        self.assertGreaterEqual(job_minutes, needed)

    def test_launch_step_alone_never_fails_the_job(self) -> None:
        self.assertRegex(self.launch, r"\n\s+continue-on-error: true\n")
        self.assertIn("if: always()", self.record)

    def test_cannot_run_is_an_infra_fault_warning_not_red(self) -> None:
        arm = case_arm(self.record, "cannot-run")
        self.assertIn("::warning", arm)
        self.assertIn("infra fault", arm)
        self.assertNotIn("exit 1", arm)

    def test_a_crash_still_fails_the_job_after_the_verdict_is_written(self) -> None:
        arm = case_arm(self.record, "crash")
        self.assertIn("::error", arm)
        self.assertIn("exit 1", arm)
        self.assertLess(
            self.record.index('echo "verdict=$verdict" >> "$GITHUB_OUTPUT"'),
            self.record.index('case "$verdict" in'),
        )


if __name__ == "__main__":
    unittest.main()
