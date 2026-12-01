"""The Swift logic ratchet starts on a landing head that grows Swift (goal swift-share-falls).

Leo: "4. swift to anything but swift (i was seeing y'all like... literally the same thing in rust instead of swift
was faster ...". swift-logic-delta.py --gate asks a Swift-growing pull request for a `Swift-growth:` reason, but
before `land_affected` pr-router skipped swift-acpmux-protocol.yml on every affected-tier landing head ("landing on
the affected tier: the full tier runs once an hour"), so it judged none: cmux#46130 (+452 swift_logic_lines, router
run 46329431693) and the 27 other pull requests over +50 merged in the 12 h to 2026-11-30T03Z all show it SKIPPED.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import pr_router  # noqa: E402

NAME = "swift-acpmux-protocol.yml"
SWIFT = "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Overlay/NativePopupContent.swift"


class SwiftLogicRatchetRoute(unittest.TestCase):
    def setUp(self) -> None:
        self.callees = pr_router.load_manifest()
        repo = {"full_name": "manaflow-ai/cmux"}
        self.pr = {"draft": False, "head": {"repo": repo}, "base": {"ref": "feat-cmux-next", "repo": repo},
                   "labels": [{"name": "ready-to-land"}]}

    def route(self, action: str, path: str) -> tuple[bool, str]:
        event = {"action": action, "label": {"name": "ready-to-land"}, "pull_request": self.pr}
        tier = pr_router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
        self.assertTrue(pr_router.head_tier.land_affected(tier))
        start, why = pr_router.route(event, self.callees, [path], decided=tier)
        return NAME in start, why[NAME]

    def test_a_landing_head_that_changes_swift_starts_it(self) -> None:
        for action in ("labeled", "synchronize"):
            with self.subTest(action=action):
                starts, why = self.route(action, SWIFT)
                self.assertTrue(starts, why)

    def test_a_landing_head_that_changes_no_swift_skips_it(self) -> None:
        starts, why = self.route("synchronize", "cmux-tui/crates/cmux-config/src/lib.rs")
        self.assertFalse(starts, why)


if __name__ == "__main__":
    unittest.main()
