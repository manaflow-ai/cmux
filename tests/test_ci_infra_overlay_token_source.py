"""Detector: the cmux-infra overlay step's git calls must not inherit GIT_CONFIG_* from a job-token step.

Nightly runs 48299850338..48313146431 (2026-12-09): on the self-hosted Macs a step before the overlay exports
GIT_CONFIG_KEY_n=http.https://github.com/.extraheader (empty, then the job's GITHUB_TOKEN) through GITHUB_ENV.
git reads those after -c, so the overlay sent the job token and cmux-infra answered "repository not found".
The overlay now reads public ci-infra/stable with no token, and an expired job header still fails a public read.
This fails if (a) the overlay step does not export GIT_CONFIG_COUNT=0 before its first git call, or (b) a
network git call keeps a header.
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
        reset = re.search(r"export [^\n]*GIT_CONFIG_COUNT=0", step).start()
        firsts = [i for i in (step.find(" ls-remote "), step.find("git init"), step.find("g() {")) if i >= 0]
        self.assertTrue(firsts)
        self.assertLess(reset, min(firsts))

    def test_overlay_network_calls_send_no_header(self) -> None:
        step = overlay_step()
        # Comments name fetches too ("a missed fetch never fails the job"); only commands count.
        calls = [l for l in step.splitlines() if (" fetch " in l or "g() {" in l) and not l.lstrip().startswith("#")]
        self.assertGreaterEqual(len(calls), 2)
        for line in calls:
            self.assertIn("-c http.extraheader= ", line)
        self.assertNotIn("$auth", step)


if __name__ == "__main__":
    unittest.main()
