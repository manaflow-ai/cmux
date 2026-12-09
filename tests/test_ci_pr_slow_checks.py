#!/usr/bin/env python3
"""The PR checks over 5 min are named, classed and bounded.

.github/pr-slow-checks.json lists every pull request check whose job p50 is over 300 s, each as
gate_allowed (may keep a PR over 5 min, within budget_p90_s), post_merge (should run after the merge; status
moved once listed in .github/post-merge-checks.json merge_tier.post_merge) or must_shrink (owner shrinks it).
This test fails when a row is under the threshold, has no class, a gate runs past its budget, a moved row is
not in the merge tier, or a queued or shrinking row has no owner. Leo, 2026-12-05: "any full wall time <5min
for prs i think is maybe ok if it's specific ones, and to have them run even after merge".
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LIST = ROOT / ".github" / "pr-slow-checks.json"
TIER = ROOT / ".github" / "post-merge-checks.json"
ROUTER = ROOT / "scripts" / "ci" / "pr_router.json"
ROUTER = ROOT / "scripts" / "ci" / "pr_router.json"
CLASSES = ("gate_allowed", "post_merge", "must_shrink")


def problems(doc: dict, tier: dict) -> list[str]:
    out = []
    floor = doc.get("threshold_s")
    listed = {str(v.get("workflow")) for v in ((tier.get("merge_tier") or {}).get("post_merge") or {}).values()}
    listed |= set(((tier.get("merge_tier") or {}).get("post_merge") or {}))
    for name, row in (doc.get("checks") or {}).items():
        if row.get("class") not in CLASSES:
            out.append(f"{name}: class must be one of {CLASSES}")
            continue
        if not isinstance(row.get("p50_s"), (int, float)) or not isinstance(floor, int) or row["p50_s"] <= floor:
            out.append(f"{name}: p50_s {row.get('p50_s')} is not over the {floor} s threshold; drop the row")
        if not row.get("why"):
            out.append(f"{name}: says no why")
        if row["class"] == "gate_allowed" and not (isinstance(row.get("budget_p90_s"), int)
                                                   and row.get("p90_s", 1e9) <= row["budget_p90_s"]):
            out.append(f"{name}: a gate needs p90_s within budget_p90_s")
        if row["class"] in ("post_merge", "must_shrink") and not row.get("owner"):
            out.append(f"{name}: needs an owner")
        if row["class"] == "post_merge":
            if row.get("status") not in ("moved", "queued"):
                out.append(f"{name}: status must be moved or queued")
            if row.get("status") == "moved" and (row.get("workflow") not in listed):
                out.append(f"{name}: status moved but {row.get('workflow')} is not in merge_tier.post_merge")
            if not row.get("workflow"):
                out.append(f"{name}: names no workflow file")
    return out


class PrSlowChecksTest(unittest.TestCase):
    def setUp(self) -> None:
        self.doc = json.loads(LIST.read_text())
        self.tier = json.loads(TIER.read_text())

    def test_the_list_is_clean(self) -> None:
        self.assertEqual(problems(self.doc, self.tier), [])

    def test_a_post_merge_row_names_a_workflow_that_exists(self) -> None:
        for name, row in self.doc["checks"].items():
            if row["class"] == "post_merge":
                self.assertTrue((ROOT / ".github" / "workflows" / row["workflow"]).is_file(), name)

    def test_a_moved_row_no_longer_gates_a_pull_request(self) -> None:
        # A listed post_merge check must be post_merge_only in the router and must run on the push.
        callees = json.loads(ROUTER.read_text())["callees"]
        for name, row in self.doc["checks"].items():
            if row["class"] == "post_merge" and row.get("status") == "moved":
                self.assertTrue((callees.get(row["workflow"]) or {}).get("post_merge_only"),
                                f"{name}: moved, but pr_router.json still starts {row['workflow']} on pull requests")
                wf = (ROOT / ".github" / "workflows" / row["workflow"]).read_text()
                self.assertRegex(wf, r"(?m)^  push:\n    branches: \[feat-cmux-next\]", f"{name}: no push trigger")

    def test_a_moved_row_no_longer_gates_a_pull_request(self) -> None:
        # A listed post_merge check must be post_merge_only in the router and must run on the push.
        callees = json.loads(ROUTER.read_text())["callees"]
        for name, row in self.doc["checks"].items():
            if row["class"] == "post_merge" and row.get("status") == "moved":
                self.assertTrue((callees.get(row["workflow"]) or {}).get("post_merge_only"),
                                f"{name}: moved, but pr_router.json still starts {row['workflow']} on pull requests")
                wf = (ROOT / ".github" / "workflows" / row["workflow"]).read_text()
                self.assertRegex(wf, r"(?m)^  push:\n    branches: \[feat-cmux-next\]", f"{name}: no push trigger")

    def test_the_detector_catches_each_fault(self) -> None:
        base = {"threshold_s": 300, "checks": {}}
        def one(row: dict) -> list[str]:
            return problems({**base, "checks": {"c": row}}, {})
        good = {"class": "gate_allowed", "p50_s": 400, "p90_s": 500, "budget_p90_s": 600, "why": "x"}
        self.assertEqual(one(good), [])
        self.assertTrue(one({**good, "p50_s": 200}))
        self.assertTrue(one({**good, "class": "other"}))
        self.assertTrue(one({**good, "p90_s": 700}))
        self.assertTrue(one({**good, "why": ""}))
        moved = {"class": "post_merge", "status": "moved", "workflow": "w.yml", "p50_s": 400, "why": "x", "owner": "o"}
        self.assertTrue(one(moved))
        self.assertEqual(problems({**base, "checks": {"c": moved}},
                                  {"merge_tier": {"post_merge": {"w.yml": {"workflow": "w"}}}}), [])
        self.assertTrue(one({**moved, "status": "queued", "owner": ""}))


if __name__ == "__main__":
    unittest.main()
