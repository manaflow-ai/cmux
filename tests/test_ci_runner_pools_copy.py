#!/usr/bin/env python3
"""feat-cmux-next's copy of the runner pools equals main's, the copy scripts/ci/runner_pools.py reads.

main declares the pools (.github/runners.json `pools`) and its scheduled watch keeps RUNNER_POOLS on a live
member of each. feat-cmux-next's workflows read fromJSON(vars.RUNNER_POOLS).<pool>, and its tests resolve those
reads from the copy here (tests/runs_on_labels.py pool_members()). A pool added on main, or a member changed
there, is copied here in the same change. The comparison fetches origin/main when the checkout lacks it
(tests/git_history.py require_branch_file); it fails on CI and skips elsewhere only when main cannot be fetched.
"""

from __future__ import annotations

import importlib.util
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from runs_on_labels import declared_pools  # noqa: E402

_spec = importlib.util.spec_from_file_location("git_history", ROOT / "tests" / "git_history.py")
GIT_HISTORY = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(GIT_HISTORY)


def main_pools() -> dict[str, list[str]] | None:
    text = GIT_HISTORY.require_branch_file(ROOT, "main", ".github/runners.json")
    pools = json.loads(text).get("pools")
    if pools is None:
        return None
    return {name: list(spec["members"]) for name, spec in pools.items() if not name.startswith("$")}


class PoolsCopy(unittest.TestCase):
    def test_every_pool_read_names_a_declared_pool(self) -> None:
        import re
        read = re.compile(r"fromJSON\(vars\.RUNNER_POOLS\)\.([a-z][a-z0-9_]*)")
        pools = declared_pools()
        for workflow in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            for name in set(read.findall(workflow.read_text(encoding="utf-8"))):
                with self.subTest(workflow=workflow.name, pool=name):
                    self.assertIn(name, pools, "an undeclared pool reads as '' and its job queues forever")

    def test_the_copy_equals_mains_pools(self) -> None:
        upstream = main_pools()
        if upstream is None:
            self.skipTest("main declares no pools yet")
        copy = declared_pools()
        self.assertEqual(sorted(copy), sorted(upstream), "the copy declares a different set of pools than main")
        for name, members in upstream.items():
            with self.subTest(pool=name):
                self.assertEqual(copy.get(name), members)


if __name__ == "__main__":
    unittest.main()
