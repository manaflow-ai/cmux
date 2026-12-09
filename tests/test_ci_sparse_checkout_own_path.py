#!/usr/bin/env python3
"""An allow-list sparse checkout gets its own `path:`, so it never turns a reused full checkout sparse.

A runner on an owned host keeps its work folder between jobs. When a job checks out a narrow sparse tree
into the default path ($GITHUB_WORKSPACE) after another job left a full checkout there, actions/checkout
turns that full tree sparse in place: git updates or removes every file outside the patterns. On cmux#73632
(run 47677138728, 2026-12-06) that was about 80,825 files, and "Checkout the merge ref" in cmux-next fast
gates' compile route ran into its 3-minute timeout with no code fault. A checkout into its own path touches
only its own folder, whatever the workspace holds.

It fails when

  (a) an actions/checkout step whose sparse-checkout lists only the paths it names (its first pattern is
      not "/*") has no `path:` and its workflow and job are not in .github/sparse-checkout-default-path.json;
  (b) an entry there no longer has such a checkout (the list only shrinks).

The list is the debt this test found when it was added; move a job off it by giving its checkout a path and
its later run steps that working-directory. `--write` rewrites the list to what is left.
"""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
TABLE = ROOT / ".github" / "sparse-checkout-default-path.json"
SCHEMA = "sparse-checkout-default-path/v1"


def default_path_sparse() -> list[str]:
    """"workflow:job" for each job with an allow-list sparse checkout into the default path."""
    out = set()
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        doc = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for job_id, job in (doc.get("jobs") or {}).items():
            for step in (job or {}).get("steps") or []:
                step = step or {}
                if not str(step.get("uses") or "").startswith("actions/checkout@"):
                    continue
                options = step.get("with") or {}
                raw = options.get("sparse-checkout")
                pats = [x.strip() for x in str(raw or "").splitlines() if x.strip()]
                if pats and pats[0] != "/*" and not options.get("path"):
                    out.add(f"{path.name}:{job_id}")
    return sorted(out)


def listed() -> list[str]:
    data = json.loads(TABLE.read_text(encoding="utf-8"))
    assert data.get("schema") == SCHEMA, f"{TABLE.name}: schema is not {SCHEMA}"
    return list(data["jobs"])


class SparseCheckoutOwnPathTest(unittest.TestCase):
    def test_no_new_default_path_sparse_checkout(self):
        new = sorted(set(default_path_sparse()) - set(listed()))
        self.assertEqual(new, [], "give these sparse checkouts their own path: (and their later run steps that "
                                  f"working-directory): {new}")

    def test_the_list_only_names_live_debt(self):
        gone = sorted(set(listed()) - set(default_path_sparse()))
        self.assertEqual(gone, [], f"remove from {TABLE.name} (python3 {Path(__file__).name} --write): {gone}")

    def test_the_jobs_that_timed_out_have_their_own_path(self):
        found = set(default_path_sparse())
        for job in ("cmux-next-fast-gates.yml:compile-route", "pr-router.yml:route", "pr-router.yml:ios-fast-status"):
            self.assertNotIn(job, found)


if __name__ == "__main__":
    if sys.argv[1:] == ["--write"]:
        TABLE.write_text(json.dumps({"schema": SCHEMA, "jobs": default_path_sparse()}, indent=1) + "\n",
                         encoding="utf-8")
        sys.exit(0)
    unittest.main()
