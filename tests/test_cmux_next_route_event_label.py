"""A labeled run routes on the label that fired it, even if a bot removed it before path_route read the live labels.

cmux#82820: the full-ci quota bot took full-ci off 2 s after adding it, the live read missed it, and the Mac jobs
were deferred, so a PR that asked for full CI got partial CI.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CLASSIFY = ROOT / "scripts/ci/cmux-next-steps/classify-pull-request-paths.sh"


def label_block() -> str:
    """The classifier's pull_request label read: from the live read up to the branch for other events."""
    text = CLASSIFY.read_text(encoding="utf-8")
    start = text.index("  # Live labels on every attempt")
    end = text.index("\nelse\n", start)
    return text[start:end]


class RouteKeepsTheEventLabelTest(unittest.TestCase):
    def route_labels(self, live: str, **env: str) -> str:
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp, "gh")
            fake.write_text("#!/bin/sh\nprintf '%s\\n' " + repr(live) + "\n", encoding="utf-8")
            fake.chmod(0o755)
            script = "set -euo pipefail\n%s\nprintf '%%s' \"$labels\"\n" % label_block()
            base = {"PATH": tmp + os.pathsep + os.environ["PATH"], "GITHUB_REPOSITORY": "o/r", "PR_NUMBER": "1",
                    "PR_BASE_REF": "feat-cmux-next", "CI_FULL_CI_ONE_SHOT": "1", "EVENT_LABELS": ""}
            done = subprocess.run(["bash", "-c", script], check=True, env={**base, **env}, capture_output=True,
                                  text=True, stdin=subprocess.DEVNULL)
            return done.stdout

    def test_full_ci_taken_off_by_the_quota_bot_still_routes_full(self) -> None:
        got = self.route_labels("risk:normal", EVENT_ACTION="labeled", EVENT_LABEL="full-ci")
        self.assertIn("full-ci", got.split(","))

    def test_a_label_still_on_is_not_doubled(self) -> None:
        got = self.route_labels("full-ci,risk:normal", EVENT_ACTION="labeled", EVENT_LABEL="full-ci")
        self.assertEqual(got.split(",").count("full-ci"), 1)

    def test_full_ci_stays_one_shot_for_other_events(self) -> None:
        got = self.route_labels("full-ci", EVENT_ACTION="synchronize", EVENT_LABEL="")
        self.assertNotIn("full-ci", got.split(","))
        got = self.route_labels("full-ci", EVENT_ACTION="labeled", EVENT_LABEL="risk:normal")
        self.assertNotIn("full-ci", got.split(","))


if __name__ == "__main__":
    unittest.main()
