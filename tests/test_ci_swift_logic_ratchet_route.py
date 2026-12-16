"""The Swift logic ratchet starts on a landing head that grows Swift (goal swift-share-falls).

Leo: "4. swift to anything but swift (i was seeing y'all like... literally the same thing in rust instead of swift
was faster ...". swift-logic-delta.py --gate asks a Swift-growing pull request for a `Swift-growth:` reason, but
before `land_affected` pr-router skipped swift-acpmux-protocol.yml on every affected-tier landing head ("landing on
the affected tier: the full tier runs once an hour"), so it judged none: cmux#46130 (+452 swift_logic_lines, router
run 46329431693) and the 27 other pull requests over +50 merged in the 12 h to 2026-11-30T03Z all show it SKIPPED.

Its red says "add a line `Swift-growth: <reason>` to the description (editing it re-runs this check)", but an edit is
not a landing head: cmux#85293 (2026-12-16) added the line after its land-time red, and router run 49736513998 (the
`edited` event) skipped swift-acpmux-protocol.yml as "not handed off to land yet", so the lane pushed an empty commit,
which the same-change rule also skipped. A description edit that adds or removes the line a callee reads
(`body_lines`) now starts that callee when its changed files reach it, whatever the head's tier.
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

    def edit(self, old: str, new: str, path: str = SWIFT) -> tuple[bool, str]:
        repo = {"full_name": "manaflow-ai/cmux"}
        pr = {"draft": False, "head": {"repo": repo, "ref": "lane/x"}, "base": {"ref": "feat-cmux-next", "repo": repo},
              "labels": [], "user": {"login": "cmux-agents-lanes[bot]", "type": "Bot"}, "body": new}
        event = {"action": "edited", "changes": {"body": {"from": old}}, "pull_request": pr}
        tier = pr_router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
        self.assertEqual(tier[0], "cheap", tier)  # not handed off to land: the tier alone starts no land_affected callee
        start, why = pr_router.route(event, self.callees, [path], decided=tier)
        return NAME in start, why[NAME]

    def test_adding_the_growth_line_to_the_description_re_runs_it(self) -> None:
        # The red's own words: "editing it re-runs this check" (cmux#85293, router run 49736513998 skipped it).
        self.assertIn("re-runs this check", (ROOT / "scripts/cmux-next/swift-logic-delta.py").read_text())
        for old, new in (("intro\n", "intro\nSwift-growth: AppKit plumbing\n"),
                         ("intro\nSwift-growth: AppKit plumbing\n", "intro\n")):
            with self.subTest(old=old, new=new):
                starts, why = self.edit(old, new)
                self.assertTrue(starts, why)

    def test_an_edit_that_leaves_the_growth_line_alone_does_not_start_it(self) -> None:
        starts, why = self.edit("intro\n", "intro, longer\n")
        self.assertFalse(starts, why)

    def test_an_edit_on_a_change_with_no_swift_does_not_start_it(self) -> None:
        starts, why = self.edit("intro\n", "intro\nSwift-growth: x\n", "cmux-tui/crates/cmux-config/src/lib.rs")
        self.assertFalse(starts, why)

    def test_a_landing_head_that_changes_no_swift_skips_it(self) -> None:
        starts, why = self.route("synchronize", "cmux-tui/crates/cmux-config/src/lib.rs")
        self.assertFalse(starts, why)


if __name__ == "__main__":
    unittest.main()
