#!/usr/bin/env python3
"""A workflow step that runs a moved step body (`bash -e scripts/ci/cmux-next-steps/X.sh`) comes after a root
checkout that carries X.sh.

cmux-next.yml moved inline `run: |` blocks into scripts/ci/cmux-next-steps/ to stay under its size budget. A step
in a job with no checkout before it (path_route's "Pool mirror: Checkout" is the checkout itself; report and verdict
jobs never check out) then failed with "bash: scripts/ci/cmux-next-steps/path_route-pool-mirror-checkout.sh: No such
file or directory" (run 47231586193). Such a block stays inline. A sparse checkout has to list the script too.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))

from test_ci_sparse_checkout_runs import _checkout_has  # noqa: E402

CALL = re.compile(r"^bash -e (scripts/ci/cmux-next-steps/[\w.-]+\.sh)$")


def uncarried(workflow: dict) -> list[str]:
    bad = []
    for name, job in ((workflow or {}).get("jobs") or {}).items():
        checked_out = False
        spec = None
        cone = True
        for step in job.get("steps") or []:
            uses = str(step.get("uses", ""))
            if uses.startswith("actions/checkout"):
                w = step.get("with") or {}
                if str(w.get("path", "")).strip("/") in ("", "."):
                    checked_out = True
                    spec = w.get("sparse-checkout")
                    cone = str(w.get("sparse-checkout-cone-mode", True)).lower() != "false"
                    if spec is not None and "${{" in str(spec):
                        spec = None
                continue
            m = CALL.match(str(step.get("run", "")).strip())
            if not m:
                continue
            if not checked_out:
                bad.append(f"job {name} step {step.get('name')!r}: {m.group(1)} runs before any checkout")
            elif not _checkout_has(spec, cone, m.group(1)):
                bad.append(f"job {name} step {step.get('name')!r}: {m.group(1)} is outside its sparse checkout")
    return bad


class MovedStepBodiesAreCheckedOut(unittest.TestCase):
    def test_every_workflow(self):
        import yaml

        bad = []
        for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            bad += [f"{wf.relative_to(ROOT)} {g}" for g in uncarried(yaml.safe_load(wf.read_text()))]
        self.assertEqual(bad, [], "keep these step bodies inline in the workflow, or check the script out first")

    def test_the_path_route_shape_is_caught(self):
        call = "bash -e scripts/ci/cmux-next-steps/a.sh"
        wf = {"jobs": {"p": {"steps": [{"name": "Pool mirror: Checkout", "run": call},
                                       {"uses": "actions/checkout@x"}, {"run": call}]}}}
        self.assertEqual(uncarried(wf),
                         ["job p step 'Pool mirror: Checkout': scripts/ci/cmux-next-steps/a.sh runs before any checkout"])
        wf = {"jobs": {"s": {"steps": [
            {"uses": "actions/checkout@x", "with": {"sparse-checkout": "/.github/\n", "sparse-checkout-cone-mode": False}},
            {"name": "r", "run": call}]}}}
        self.assertEqual(uncarried(wf),
                         ["job s step 'r': scripts/ci/cmux-next-steps/a.sh is outside its sparse checkout"])
        wf["jobs"]["s"]["steps"][0]["with"]["sparse-checkout"] += "/scripts/ci/cmux-next-steps/\n"
        self.assertEqual(uncarried(wf), [])
        wf = {"jobs": {"o": {"steps": [{"uses": "actions/checkout@x", "with": {"path": "other"}}, {"run": call}]}}}
        self.assertEqual(len(uncarried(wf)), 1)


if __name__ == "__main__":
    unittest.main()
