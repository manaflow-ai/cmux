"""A title edit reaches the router whenever the UI proof gate's fix rule could change its verdict.

cmux#78596 (2026-12-09): retitled "cmux NEXT chief inspector: fix the stale committed page ...", which
ui_proof_verdict.FIX_TITLE passes, but pr-router.yml routed a title edit only on titles starting with fix, hotfix or
bugfix, so no run re-judged cmux/ui-proof. The route job's `if:` now takes any title holding "fix" (GitHub's
contains() ignores case), a superset of FIX_TITLE.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ui_proof_verdict as u  # noqa: E402

FIX_TITLES = (
    "fix: a", "fix(sidebar): a", "Fix the tab bar", "Fixes the row", "hotfix: a", "bugfix(x)!: a",
    "cmux NEXT chief inspector: fix the stale committed page (nightly base red)",
    "Update cards: fix the stale badge", "Gallery health fix: the crop", "Sidebar: hotfix the drag",
)


def route_if() -> str:
    wf = yaml.safe_load((ROOT / ".github/workflows/pr-router.yml").read_text())
    return wf["jobs"]["route"]["if"]


def title_edit_routes(cond: str, title: str, old: str) -> bool:
    """The title part of the route `if:` for an edit, evaluated for TITLE and OLD: only the contains()/startsWith()
    terms on the title are read, so the test fails if the trigger goes back to a narrower form."""
    terms = re.findall(r"(contains|startsWith)\(github\.event\.(pull_request\.title|changes\.title\.from), '([^']*)'\)",
                       cond)
    assert terms, "the route if: reads no title"
    for fn, field, needle in terms:
        value = (title if field == "pull_request.title" else old).lower()
        if (needle.lower() in value) if fn == "contains" else value.startswith(needle.lower()):
            return True
    return False


class FixTitleEditTest(unittest.TestCase):
    def test_every_gate_fix_title_routes_on_an_edit(self) -> None:
        cond = route_if()
        for title in FIX_TITLES:
            with self.subTest(title=title):
                self.assertTrue(u.FIX_TITLE.search(title), "the gate's rule passes it")
                self.assertTrue(title_edit_routes(cond, title, "regenerate the page"), "an edit to it routes")
                self.assertTrue(title_edit_routes(cond, "regenerate the page", title), "an edit away from it routes")

    def test_an_unrelated_title_edit_does_not_route(self) -> None:
        self.assertFalse(title_edit_routes(route_if(), "Sidebar: tidy the row", "Sidebar: tidy rows"))

    def test_the_trigger_is_a_superset_of_the_rule(self) -> None:
        # Every title FIX_TITLE passes spells fix, hotfix or bugfix, so each holds "fix".
        self.assertNotIn("startsWith(github.event.pull_request.title", route_if())
        for title in ("Fixed: x", "tab bar hotfix: y", "area: bugfixes z"):
            self.assertTrue(u.FIX_TITLE.search(title) and "fix" in title.lower())


if __name__ == "__main__":
    unittest.main()
