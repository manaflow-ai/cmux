"""A base merge into a PR on the merge train still routes the checks its change reaches (cmux#74661).

cmux#74661 changed scripts/cmux-next/ensure-cef.sh (a "cmux next cef shim compile" path) and its own last commit was six
days old. land-judge boarded it on the merge train and a base merge was pushed at 252134c5b745 (2026-12-11 01:26Z); the
router read both changed paths but head_tier's idle rule gave the head `none` ("nothing runs until a new commit, the
land's merge run, or full-ci"), so the shim compile skipped and land-judge stopped compile_missing until a hand
dispatch. That base merge is the land's merge run: a `merge-train` PR is landing, so it runs the affected landing
tier (neither the idle rule's `none` nor the git-made base merge's cheap tier).
Detector: this file.
"""
from __future__ import annotations

import sys
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import pr_router  # noqa: E402

SHIM = "cmux-next-cef-shim-compile.yml"
PATHS = ["scripts/cmux-next/ensure-cef.sh", "scripts/cmux-next/tests/ensure-cef-store.test.sh"]


def event(*labels: str, draft: bool = False) -> dict:
    repo = {"full_name": "manaflow-ai/cmux"}
    pr = {"draft": draft, "number": 74661, "head": {"repo": repo, "sha": "252134c5b745"},
          "base": {"ref": "feat-cmux-next", "repo": repo}, "labels": [{"name": n} for n in labels]}
    return {"action": "synchronize", "pull_request": pr}


def facts(now: float) -> dict:
    # head_facts for a head that only merged the base, the PR's own last commit six days earlier
    return {"base_merge_only": True, "own_last": now - 6 * 86400, "by_github": False, "previous": "8d5d420699"}


class IdleRuleMergeTrain(unittest.TestCase):
    def setUp(self) -> None:
        self.callees = pr_router.load_manifest()
        self.now = time.time()

    def decide(self, ev: dict, heavy_at_land: str = "0") -> tuple[str, str]:
        # the repository's switches: the land rule on (CI_LAND_TIER), the hourly full tier (CI_LAND_FULL_PER_PR off)
        return pr_router.head_tier.tier("pull_request", ev, facts=facts(self.now), now=self.now, land_switch="1",
                                        land_full_switch="0", heavy_at_land_switch=heavy_at_land)

    def test_a_base_merge_on_the_merge_train_routes_the_shim_compile(self) -> None:
        for heavy in ("0", "1"):
            with self.subTest(heavy_at_land=heavy):
                ev = event("merge-train", "area: build-and-ci")
                decided = self.decide(ev, heavy)
                self.assertNotEqual(decided[0], "none", decided[1])
                start, why = pr_router.route(ev, self.callees, PATHS, decided=decided)
                self.assertIn(SHIM, start, why.get(SHIM))

    def test_an_idle_base_merge_off_the_train_still_runs_nothing(self) -> None:
        for ev in (event("area: build-and-ci"), event("merge-train", draft=True)):
            with self.subTest(labels=ev["pull_request"]["labels"], draft=ev["pull_request"]["draft"]):
                decided = self.decide(ev)
                self.assertEqual(decided[0], "none", decided[1])
                self.assertIn("no commit of its own", decided[1])


if __name__ == "__main__":
    unittest.main()
