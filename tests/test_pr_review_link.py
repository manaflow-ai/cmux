#!/usr/bin/env python3
"""Exercise the review comment with and without a configured feed."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


class ReviewLinkTest(unittest.TestCase):
    def test_feed_is_optional(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/pr-checks.yml").read_text())
        steps = workflow["jobs"]["advisory"]["steps"]
        advisory = next(s for s in steps if s.get("name") == "Run the advisory steps")
        self.assertEqual(advisory["env"]["FEED_URL"], "${{ vars.HQ_FEED_URL }}")

        script = ci_steps.load().steps["review-link"].run
        for feed in (None, "", "https://example.org/feed/"):
            with self.subTest(feed=feed), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                # Exercise the real Markdown generator without posting a comment.
                writer = root / "scripts/ci/pr_status.py"
                writer.parent.mkdir(parents=True)
                writer.touch()
                env = dict(PATH=os.environ["PATH"], RUNNER_TEMP=directory, SERVER="https://github.com",
                           REPOSITORY="example/project", HEAD_REF="topic", HEAD_SHA="a" * 40, PR="42")
                if feed is not None:
                    env["FEED_URL"] = feed
                subprocess.run(["bash", "-eu", "-c", script], cwd=root, env=env, check=True, timeout=15)
                line = (root / "review-link.md").read_text().splitlines()[0]
                prefix = f"[HQ feed card]({feed}?pr=42&view=all) · " if feed else ""
                self.assertIn(f"): {prefix}[gallery before/after runs]", line)
                self.assertIn("[checks](https://github.com/example/project/pull/42/checks?", line)


if __name__ == "__main__":
    unittest.main()
