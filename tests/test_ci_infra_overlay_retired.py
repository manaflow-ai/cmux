#!/usr/bin/env python3
"""RFD 0284: the reusable ci-infra-overlay.yml is retired; no workflow brings it back.

Each job lays ci-stable scripts/ci itself with .github/actions/ci-infra-lay. The old form spent one extra Linux runner
per workflow run on a fetch-and-upload job (the ci-infra-overlay job) and made every job that read scripts/ci wait on
it: on one-file pull request pushes it was 44 of 556 and 101 of 1308 jobs. This guard refuses, in any workflow or
action: the reusable workflow file itself, a call of it, a job named ci-infra-overlay, and a download of its
ci-infra-overlay-* artifacts.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GITHUB = ROOT / ".github"
RETIRED = GITHUB / "workflows" / "ci-infra-overlay.yml"
PATTERNS = (
    ("a call of the retired reusable workflow", re.compile(r"uses:\s*[\'\"]?\./\.github/workflows/ci-infra-overlay\.ya?ml")),
    ("a ci-infra-overlay job", re.compile(r"^  ci-infra-overlay:\s*$", re.M)),
    ("a download of the retired ci-infra-overlay-* artifacts", re.compile(r"(?:pattern|name):\s*[\'\"]?ci-infra-overlay-")),
)


def findings(root: Path = GITHUB) -> list[str]:
    out = []
    for path in sorted([*root.glob("workflows/*.y*ml"), *root.glob("actions/**/*.y*ml")]):
        if path.name.startswith("ci-infra-overlay."):
            out.append(f"{path.relative_to(root.parent)}: the retired reusable workflow is back")
            continue
        text = path.read_text(encoding="utf-8")
        for what, pattern in PATTERNS:
            if pattern.search(text):
                out.append(f"{path.relative_to(root.parent)}: {what}; lay ci-stable with ./.github/actions/ci-infra-lay")
    return out


class OverlayRetired(unittest.TestCase):
    def test_no_workflow_brings_the_overlay_back(self) -> None:
        self.assertFalse(RETIRED.exists(), f"{RETIRED.relative_to(ROOT)} is retired (RFD 0284)")
        self.assertEqual(findings(), [])

    def test_the_guard_sees_each_old_form(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / ".github"
            (root / "workflows").mkdir(parents=True)
            (root / "workflows" / "a.yml").write_text(
                "jobs:\n  ci-infra-overlay:\n    uses: ./.github/workflows/ci-infra-overlay.yml\n"
                "  b:\n    steps:\n      - uses: actions/download-artifact@x\n        with:\n"
                "          pattern: ci-infra-overlay-*\n")
            (root / "workflows" / "ok.yml").write_text(
                "jobs:\n  b:\n    steps:\n      - uses: ./.github/actions/ci-infra-lay\n")
            (root / "workflows" / "ci-infra-overlay.yml").write_text("on: workflow_call\n")
            found = findings(root)
        self.assertEqual(len([f for f in found if f.startswith(".github/workflows/a.yml")]), 3)
        self.assertIn(".github/workflows/ci-infra-overlay.yml: the retired reusable workflow is back", found)
        self.assertFalse([f for f in found if "ok.yml" in f])


if __name__ == "__main__":
    unittest.main()
