#!/usr/bin/env python3
"""A changed or unreadable shared router rejects reuse before per-callee history reads."""
import os
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pr_router as router  # noqa: E402

ENTRY = ".github/workflows/pr-router.yml"
NAMES = {"a.yml": ["first"], "b.yml": ["second"], "c.yml": ["third"]}
CALLEES = {name: {} for name in NAMES}
REPO = {"full_name": "manaflow-ai/cmux"}
EVENT = {"action": "synchronize", "pull_request": {
    "head": {"sha": "a" * 40, "repo": REPO},
    "base": {"ref": "feat-cmux-next", "repo": REPO},
    "labels": [],
}}
WHEN = "2026-12-11T00:00:00Z"
RUN = {"id": 1, "path": ENTRY + "@refs/pull/1/merge", "created_at": WHEN}
JOBS = [{"name": name, "status": "completed", "conclusion": "success",
         "started_at": WHEN, "completed_at": "2026-12-11T00:02:00Z"}
        for prefixes in NAMES.values() for name in prefixes]


class SharedInvalidatorFirst(unittest.TestCase):
    def carry(self, results):
        reads = []

        def moved(repo, base, path, since, token):
            reads.append((path, since))
            return results.get(path, False)

        with patch.dict(os.environ, {"GITHUB_REPOSITORY": REPO["full_name"],
                                     "GITHUB_RUN_ID": "99", router.SAME_HEAD_RERUN_VAR: "1"}), \
             patch.object(router, "ENTRY", SimpleNamespace(name="pr-router.yml", read_text=lambda: "")), \
             patch.object(router, "caller_names", return_value=NAMES):
            keep = router.same_head_carry(
                EVENT, ("full", "test"), CALLEES,
                runs_reader=lambda *args: [RUN], jobs_reader=lambda *args: JOBS, moved=moved,
            )
        return keep, reads

    def test_changed_or_unknown_router_requires_one_read_and_reruns_all(self):
        for verdict in (True, None):
            with self.subTest(verdict=verdict):
                keep, reads = self.carry({ENTRY: verdict})
                self.assertEqual(keep, set())
                self.assertEqual(reads, [(ENTRY, WHEN)])

    def test_unchanged_router_still_requires_each_callee_proof(self):
        keep, reads = self.carry({".github/workflows/b.yml": True, ".github/workflows/c.yml": None})
        self.assertEqual(keep, {"a.yml"})
        self.assertEqual(reads, [(ENTRY, WHEN)] + [
            (f".github/workflows/{name}", WHEN) for name in sorted(NAMES)])
        keep, reads = self.carry({})
        self.assertEqual(keep, set(NAMES))
        self.assertEqual(len(reads), 4)


if __name__ == "__main__":
    unittest.main()
