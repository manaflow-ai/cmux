"""cmux-need-secret-nightly is only for nightly and release workflows (RFD 0185; CI v2 critical band).

The owned scaler admits every job on cmux-need-secret-nightly in its critical band: first, past pressure, never
preempted. NIGHTLY jobs waited 73 min while ci-main-full-suite and a dozen dispatch and eval workflows shared that
label, so the label lost its meaning. This test refuses any other workflow on it: a credentialed job that is not a
nightly or release job runs on cmux-need-secret.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
LABEL = "cmux-need-secret-nightly"
LABEL_RE = re.compile(r"(?<![\w-])" + re.escape(LABEL) + r"(?![\w-])")

# The scaler's NIGHTLY_WORKFLOWS and RELEASE_WORKFLOWS (cmux-ci tools/owned-runners/tools/owned_elastic_runners.py),
# plus the nightly-next channel's own workflows.
NIGHTLY_OR_RELEASE = {
    "nightly", "nightly-sign", "nightly-next-tick", "nightly-next-feed-watch", "nightly-next-train",
    "nightly-next-rollback", "nightly-next-canary", "nightly-next-release-follow", "nightly-next-health", "nightly-next-launch-smoke",
    "nightly-next-rollback-drill", "auto-resume-nightly-notarization", "resume-nightly-notarization",
    "release", "stable-next", "stable-next-rollback", "cmux-tui-release", "cmux-tui-release-cut",
    "cmux-tui-release-delivery",
}


def users() -> dict[str, list[int]]:
    """{workflow stem: [line numbers]} of every workflow line outside a comment that names the label."""
    out = {}
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        lines = [n for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
                 if not line.lstrip().startswith("#") and LABEL_RE.search(line.split(" #", 1)[0])]
        if lines:
            out[path.stem] = lines
    return out


class NightlyLabelNightlyOnly(unittest.TestCase):
    def test_only_nightly_and_release_workflows_ask_for_the_nightly_label(self):
        bad = {name: lines for name, lines in users().items() if name not in NIGHTLY_OR_RELEASE}
        self.assertEqual(bad, {}, f"{LABEL} is for nightly and release workflows only (the critical band); "
                                  "a credentialed job of any other workflow runs on cmux-need-secret")

    def test_the_nightly_workflows_still_use_it(self):
        self.assertIn("nightly", users())


if __name__ == "__main__":
    unittest.main()
