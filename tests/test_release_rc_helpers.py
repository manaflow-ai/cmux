"""Keep the release-candidate signing path free of duplicate cold helper steps."""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/release.yml"


def _job(name: str) -> dict:
    document = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    return document["jobs"][name]


def _overlay_lays(job: dict) -> list[dict]:
    return [
        step
        for step in job["steps"]
        if step.get("uses", "") == "./.github/actions/ci-infra-lay"
        and (step.get("with") or {}).get("what", "scripts") == "scripts"
    ]


class ReleaseRcHelpers(unittest.TestCase):
    def test_release_signing_has_one_overlay_download(self):
        """The job lays ci-stable scripts/ci once (.github/actions/ci-infra-lay, RFD 0284)."""
        lays = _overlay_lays(_job("build-sign-notarize"))
        self.assertEqual(len(lays), 1)
        self.assertEqual(lays[0]["with"]["path"], "scripts/ci")


    def test_release_has_independent_rc_helpers(self):
        """The signing job keeps its three independent preparation helpers in parallel."""
        needs = set(_job("build-sign-notarize")["needs"])
        self.assertTrue(
            {"build-ghostty-cli-helper", "resolve-release-cmux-tui-client", "pick-sign-runner"} <= needs
        )
