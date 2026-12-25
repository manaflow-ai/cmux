#!/usr/bin/env python3
"""The router's last blocks defer the Mac jobs of a pull request (swift=false) and still ask for the land head's changed
Swift suites (swift_suites). cmux#76118's job read swift, which those blocks had cleared on every pull request since
cmux#54763, so it never ran. The workflow side is cmux's tests/test_cmux_next_pr_swift_suites.py.

Usage: python3 tests/test_cmux_next_pr_swift_suites_route.py
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

CLASSIFY = Path(__file__).resolve().parents[1] / "scripts/ci/cmux-next-steps/classify-pull-request-paths.sh"


def outputs(labels: str, swift: str = "true", head_tier: str = "cheap", **env: str) -> dict[str, str]:
    """What the step's outputs end as (a later line wins) once the route said SWIFT, from the script's own lines."""
    text = CLASSIFY.read_text(encoding="utf-8")
    kept = [line for line in text.splitlines() if line.startswith("route_")]
    cheap = text[text.index('if [[ "$head_tier" == cheap || "$head_tier" == none ]]; then'):text.index("# Whether this pull request changes the cmux-tui")]
    last = text[text.index('if [[ "$EVENT_NAME" == pull_request && "${PR_BASE_REF:-}" == feat-cmux-next'):]
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp, "out")
        out.write_text(f"swift={swift}\nnative=false\nmac_release=false\n")
        script = "\n".join(["set -euo pipefail", f"labels={labels!r}", f"head_tier={head_tier!r}", *kept, cheap, last])
        subprocess.run(["bash", "-c", script], check=True, capture_output=True, stdin=subprocess.DEVNULL, env={
            "PATH": os.environ["PATH"], "EVENT_NAME": "pull_request", "PR_BASE_REF": "feat-cmux-next",
            "PR_FAST_ONLY": "true", "GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(Path(tmp, "summary")), **env})
        return dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line)


class LandHeadSwiftSuites(unittest.TestCase):
    def test_the_land_head_asks_for_its_suites_and_no_mac_job(self) -> None:
        for tier in ("cheap", ""):
            got = outputs("ready-to-land,risk:normal", head_tier=tier)
            self.assertEqual((got["swift"], got.get("swift_suites")), ("false", "true"), tier)

    def test_no_other_head_asks(self) -> None:
        self.assertNotIn("swift_suites", outputs("risk:normal"))
        self.assertNotIn("swift_suites", outputs("ready-to-land", swift="false"))
        self.assertNotIn("swift_suites", outputs("ready-to-land", PR_BASE_REF="main"))


if __name__ == "__main__":
    unittest.main()
