"""A landing head that changes a UI host or the gallery builds them before the merge (cmux#77487).

Leo, 2026-12-09: "you guys absolutely need to be rushing to fix compile breaks man and compile breaking logic needs to
be part of fast-guards absolutely". cmux-next-ui-shells.yml was the only compile of Prototypes/UiLayerHost, and the
router left it to the hourly full tier on every landing head: cmux#77487 changed Sources/UiGallery and no check
compiled it before the merge ("ui shells build" skipped; the merged compile gate reads only Packages/macOS).
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import pr_router  # noqa: E402

NAME = "cmux-next-ui-shells.yml"


class UiShellsLandRoute(unittest.TestCase):
    def setUp(self) -> None:
        self.callees = pr_router.load_manifest()
        repo = {"full_name": "manaflow-ai/cmux"}
        self.pr = {"draft": False, "head": {"repo": repo}, "base": {"ref": "feat-cmux-next", "repo": repo},
                   "labels": [{"name": "ready-to-land"}]}

    def route(self, path: str) -> tuple[bool, str]:
        event = {"action": "labeled", "label": {"name": "ready-to-land"}, "pull_request": self.pr}
        tier = pr_router.head_tier.tier("pull_request", event, land_switch="1", land_full_switch="0")
        self.assertTrue(pr_router.head_tier.land_affected(tier))
        start, why = pr_router.route(event, self.callees, [path], decided=tier)
        return NAME in start, why[NAME]

    def test_a_landing_head_that_changes_the_gallery_or_a_host_builds_them(self) -> None:
        for path in ("Prototypes/UiLayerHost/Sources/UiGallery/UiGalleryTour.swift",
                     "Prototypes/UiLayerHost/Package.swift", "scripts/ci/ui-shell-shoot.sh"):
            with self.subTest(path=path):
                starts, why = self.route(path)
                self.assertTrue(starts, why)

    def test_a_cmux_next_source_alone_keeps_its_hourly_build(self) -> None:
        # Every CmuxNext source reaches the hosts; the fast gates and merged compile gate compile those already, and a
        # 20 min fleet build on each of their landings would slow every land.
        starts, why = self.route("Packages/macOS/CmuxNext/Sources/CmuxNext/App.swift")
        self.assertFalse(starts, why)

    def test_land_affected_true_and_globs(self) -> None:
        self.assertTrue(pr_router.land_affected_hit({"land_affected": True}, ["x"]))
        self.assertFalse(pr_router.land_affected_hit({}, ["x"]))
        self.assertTrue(pr_router.land_affected_hit({"land_affected": ["a/**"]}, None))
        self.assertFalse(pr_router.land_affected_hit({"land_affected": ["a/**"]}, ["b/c"]))

    def test_build_all_builds_the_gallery(self) -> None:
        text = (ROOT / "scripts" / "ci" / "ui-shell-shoot.sh").read_text()
        self.assertRegex(text, re.compile(r'if \[ "\$mode" = build \]; then products\+=\(cmux-ui-gallery\); fi'))


if __name__ == "__main__":
    unittest.main()
