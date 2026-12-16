#!/usr/bin/env python3
"""A description edit that adds or removes the `Swift-growth:` line re-runs the Swift logic ratchet.

The ratchet's red (cmux scripts/cmux-next/swift-logic-delta.py --gate) says "add a line `Swift-growth: <reason>` to the
description (editing it re-runs this check)". pr-router.yml's route `if:` and the ratchet job's `if:` take that edit,
but the route skipped swift-acpmux-protocol.yml on every head not yet handed off to land: cmux#85293 (2026-12-16) added
the line after its land-time red, router run 49736513998 (the `edited` event) said "not handed off to land yet", and the
lane pushed an empty commit, which the same-change rule skipped too. A callee now names the description lines it reads
(pr_router.json `body_lines`); an edit whose old or new description holds one starts it when its changed files reach it.
"""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pr_router as router  # noqa: E402

NAME = "swift-acpmux-protocol.yml"
SWIFT = "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Overlay/NativePopupContent.swift"


class BodyLineEdit(unittest.TestCase):
    def setUp(self) -> None:
        self.callees = router.load_manifest()

    def edit(self, old: str, new: str, path: str = SWIFT, action: str = "edited") -> tuple[bool, str]:
        repo = {"full_name": "manaflow-ai/cmux"}
        pr = {"draft": False, "head": {"repo": repo, "ref": "lane/x"}, "base": {"ref": "feat-cmux-next", "repo": repo},
              "labels": [], "user": {"login": "cmux-agents-lanes[bot]", "type": "Bot"}, "body": new}
        event = {"action": action, "changes": {"body": {"from": old}}, "pull_request": pr}
        tier = router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
        self.assertEqual(tier[0], "cheap", tier)  # not handed off to land: the tier alone starts no land_affected callee
        start, why = router.route(event, self.callees, [path], decided=tier)
        return NAME in start, why[NAME]

    def test_adding_or_removing_the_growth_line_re_runs_the_ratchet(self) -> None:
        for old, new in (("intro\n", "intro\nSwift-growth: AppKit plumbing\n"),
                         ("intro\nSwift-growth: AppKit plumbing\n", "intro\n"),
                         ("intro\n- swift-growth: a\n", "intro\n- swift-growth: a mirror until #1 lands\n")):
            with self.subTest(old=old, new=new):
                starts, why = self.edit(old, new)
                self.assertTrue(starts, why)

    def test_an_edit_without_the_growth_line_does_not_start_it(self) -> None:
        starts, why = self.edit("intro\n", "intro, longer\n")
        self.assertFalse(starts, why)

    def test_an_edit_on_a_change_with_no_swift_does_not_start_it(self) -> None:
        starts, why = self.edit("intro\n", "intro\nSwift-growth: x\n", "cmux-tui/crates/cmux-config/src/lib.rs")
        self.assertFalse(starts, why)

    def test_a_title_edit_does_not_start_it(self) -> None:
        repo = {"full_name": "manaflow-ai/cmux"}
        pr = {"draft": False, "head": {"repo": repo, "ref": "lane/x"}, "base": {"ref": "feat-cmux-next", "repo": repo},
              "labels": [], "user": {"login": "cmux-agents-lanes[bot]", "type": "Bot"}, "body": "Swift-growth: x\n"}
        event = {"action": "edited", "changes": {"title": {"from": "old"}}, "pull_request": pr}
        tier = router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
        start, why = router.route(event, self.callees, [SWIFT], decided=tier)
        self.assertNotIn(NAME, start, why[NAME])


if __name__ == "__main__":
    unittest.main()
