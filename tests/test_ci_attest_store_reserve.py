#!/usr/bin/env python3
"""The attestation store spends the GITHUB_TOKEN hour's reserve, not the reserve's guard.

scripts/ci/api_call_log/gh holds the hour's last API_CALL_LOG_RESERVE_FLOOR (200) core calls "for NIGHTLY attest
and publish": any call without API_CALL_LOG_RESERVE=on is refused under the floor. No step set it, so the store
that the reserve is for was refused like the rest (NIGHTLY 49269025069, 2026-12-14: attest-nightly-remote-daemon's
one POST /repos/{repo}/attestations met "held for NIGHTLY attest and publish"). Every step that runs
scripts/ci/nightly-steps/attest-store.sh now sets it, and the shim lets such a call through under the floor.
"""
from __future__ import annotations

import os
import re
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = (".github/workflows/nightly.yml", ".github/workflows/cmux-tui-artifacts.yml")
STORE = re.compile(r"^(\s+)run: bash scripts/ci/nightly-steps/attest-store\.sh ")


def store_steps(text: str) -> list[list[str]]:
    """Each attest-store step's lines from its `- name:` down to its run line."""
    lines = text.split("\n")
    steps = []
    for i, line in enumerate(lines):
        if STORE.match(line):
            j = i
            while j > 0 and not re.match(r"^\s+- ", lines[j]):
                j -= 1
            steps.append(lines[j:i + 1])
    return steps


class AttestStoreSpendsTheReserve(unittest.TestCase):
    def test_every_attest_store_step_sets_the_reserve(self) -> None:
        found = 0
        for rel in WORKFLOWS:
            for step in store_steps((ROOT / rel).read_text()):
                found += 1
                with self.subTest(workflow=rel, step=step[0].strip()):
                    self.assertTrue(any(re.match(r'^\s+API_CALL_LOG_RESERVE: "?on"?(\s|$)', s) for s in step),
                                    f"{rel}: {step[0].strip()} runs attest-store.sh without API_CALL_LOG_RESERVE=on")
        self.assertGreaterEqual(found, 2, "the nightly and cmux-tui attest store steps")

    def run_shim(self, reserve: str | None) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp, "bin")
            bin_dir.mkdir()
            log_dir = Path(tmp, "log")
            log_dir.mkdir()
            fake = bin_dir / "gh"
            # The real gh: GET /rate_limit says 50 calls left this hour; anything else is the store.
            fake.write_text('#!/bin/sh\ncase "$*" in *rate_limit*) printf "4950\\t50\\t%s\\n" "$(( $(date +%s) + 900 ))";;'
                            ' *) echo stored;; esac\n')
            fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
            env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "GH_TOKEN": "x" * 40, "API_CALL_LOG_DIR": str(log_dir),
                   "API_CALL_LOG_PACE": "off", "HOME": tmp}
            if reserve is not None:
                env["API_CALL_LOG_RESERVE"] = reserve
            done = subprocess.run(["sh", str(ROOT / "scripts/ci/api_call_log/gh"), "api", "--method", "POST",
                                   "repos/o/r/attestations", "--input", "-"],
                                  input="", capture_output=True, text=True, env=env, timeout=60)
            return done.returncode, done.stdout + done.stderr

    def test_the_shim_lets_the_store_through_under_the_floor(self) -> None:
        rc, out = self.run_shim("on")
        self.assertEqual((rc, out.strip()), (0, "stored"))

    def test_the_shim_still_holds_a_routine_call_under_the_floor(self) -> None:
        rc, out = self.run_shim(None)
        self.assertEqual(rc, 1)
        self.assertIn("held for NIGHTLY attest and publish", out)


if __name__ == "__main__":
    unittest.main()
