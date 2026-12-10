#!/usr/bin/env python3
"""nightly.yml's "Summarize the reel" step: scripts/cmux-next/media/reel_summary.py writes the step summary.

The summary used to be an inline heredoc in nightly.yml; it moved to a script so the workflow keeps room
under GitHub's workflow file limit (tests/test_ci_workflow_file_size.py). raw.githubusercontent.com shows
the reel's index.html as text, so the summary carries the clip list itself.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/media/reel_summary.py"
WORKFLOW = ROOT / ".github/workflows/nightly.yml"


def summarize(report: dict, log: str) -> str:
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "reel.json").write_text(json.dumps(report))
        (Path(tmp) / "reel.log").write_text(log)
        return subprocess.run([sys.executable, "-I", str(SCRIPT), f"{tmp}/reel.json", f"{tmp}/reel.log"],
                              check=True, capture_output=True, text=True).stdout


class ReelSummaryTests(unittest.TestCase):
    def test_lists_each_pr_with_its_clip_and_links_the_reel(self):
        out = summarize({"build": "123", "prs": [
            {"pr": 7, "title": "a | b\nc", "tour": "tour", "clip": "https://x.test/7.mp4"},
            {"pr": 8, "title": "no clip", "clip": "file:///tmp/8.mp4"}]},
            "noise\nhttps://x.test/123/reel.mp4\n")
        self.assertIn("### cmux NEXT nightly reel, build 123", out)
        self.assertIn("[Reel (mp4)](https://x.test/123/reel.mp4)", out)
        self.assertIn("| #7 | a \\| b c | [tour](https://x.test/7.mp4) |", out)
        self.assertIn("| #8 | no clip | no clip |", out)

    def test_no_reel_url_says_no_pr_has_a_clip(self):
        out = summarize({"build": "5", "prs": []}, "")
        self.assertIn("No pull request in this build has a tour clip.", out)

    def test_the_workflow_runs_the_script(self):
        self.assertIn("scripts/cmux-next/media/reel_summary.py", WORKFLOW.read_text())


if __name__ == "__main__":
    unittest.main()
