"""Detector: the cmux-infra overlay step's git calls must not inherit GIT_CONFIG_* from a job-token step.

Nightly runs 48299850338..48313146431 (2026-12-09): on the self-hosted Macs a step before the overlay exports
GIT_CONFIG_KEY_n=http.https://github.com/.extraheader (empty, then the job's GITHUB_TOKEN) through GITHUB_ENV.
git reads those after -c, so the overlay sent the job token and cmux-infra answered "repository not found".
This fails if (a) the overlay step does not export GIT_CONFIG_COUNT=0 before its first git call, or (b) its
"not found" does not say whose token cmux-infra saw.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

WF = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"


def overlay_step() -> str:
    text = WF.read_text(encoding="utf-8")
    m = re.search(r"^      - &ci-infra-scripts\n(.*?)(?=^      - )", text, re.S | re.M)
    assert m, "the &ci-infra-scripts step is gone"
    return m.group(1)


class OverlayTokenSource(unittest.TestCase):
    def test_a_job_token_step_precedes_so_the_reset_is_needed(self) -> None:
        self.assertIn("GIT_CONFIG_COUNT=$((n+2))", WF.read_text(encoding="utf-8"))

    def test_git_config_env_is_cleared_before_the_first_git_call(self) -> None:
        step = overlay_step()
        reset = step.index("export GIT_CONFIG_COUNT=0")
        firsts = [i for i in (step.find(" ls-remote "), step.find("git init"), step.find("g() {")) if i >= 0]
        self.assertTrue(firsts)
        self.assertLess(reset, min(firsts))

    def test_overlay_git_calls_send_the_infra_header(self) -> None:
        step = overlay_step()
        calls = [l for l in step.splitlines() if "ls-remote" in l or "g() {" in l]
        self.assertGreaterEqual(len(calls), 2)
        for line in calls:
            self.assertIn('-c "http.extraheader=$auth"', line)

    def test_a_not_found_names_the_job_token(self) -> None:
        self.assertIn("::error::cmux-infra answered not found: the token cmux-infra saw is the job's own token",
                      overlay_step())


if __name__ == "__main__":
    unittest.main()
