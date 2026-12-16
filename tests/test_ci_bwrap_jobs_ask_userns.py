#!/usr/bin/env python3
"""Reserve the one-job VM for bwrap by asking for `cmux-has-netem` alone.

bwrap needs an unprivileged user namespace. Plain `cmux-linux` also starts on container runners that have none, and
there the job's own probe fails before any test runs: `bwrap: No permissions to create new namespace`
(cmux-tui-sdks.yml `code-mode MCP cancellation`, job 150870094249 of run 49047622890; the same job passed on a VM in
run 49058107668). Only one-job VMs carry `cmux-has-netem`. Adding `cmux-linux` also lets a generic Linux job
take the VM before the bwrap job can start.
Run: python3 tests/test_ci_bwrap_jobs_ask_userns.py
"""
from __future__ import annotations

import re
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

OWNED = "cmux-linux"
USERNS = "cmux-has-netem"
BWRAP = re.compile(r"(^|[\s;&|(`$])bwrap\s")


def runs_bwrap(job: dict) -> bool:
    return any(BWRAP.search(str(s.get("run", ""))) for s in job.get("steps") or [] if isinstance(s, dict))


def violations(directory: Path) -> list[str]:
    docs = {p.name: workflow_jobs.document(p) or {} for p in sorted(directory.glob("*.y*ml"))}
    tree = workflow_jobs.Workflows(docs)
    out = []
    for name, doc in docs.items():
        for job_id, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict) or not runs_bwrap(job):
                continue
            # A job with no runs-on (a reusable-workflow call) has no cells.
            cells = workflow_jobs.runs_on_label_cells(job, name, tree)
            if cells is None:
                out.append(f"{name}#{job_id}: runs-on unresolved")
                continue
            for cell in cells:
                text = " ".join(cell)
                # A label list is one cell; a string runs-on is one expression whose literal branches are the routes.
                labels, _ = workflow_jobs.runs_on_values({"runs-on": text}, name, tree)
                if OWNED in labels:
                    out.append(f"{name}#{job_id}")
                    break
    return out


class BwrapJobsAskUserns(unittest.TestCase):
    def test_bwrap_jobs_leave_the_shared_linux_pool(self):
        workflows = ROOT / ".github" / "workflows"
        self.assertEqual(violations(workflows), [], f"ask for {USERNS} alone to reserve the VM for bwrap")

    def test_owned_bwrap_routes_keep_the_vm(self):
        for name, job_id in (("cmux-tui.yml", "test"), ("cmux-tui-sdks.yml", "code-mode")):
            with self.subTest(workflow=name, job=job_id):
                job = workflow_jobs.document(ROOT / ".github" / "workflows" / name)["jobs"][job_id]
                labels, _ = workflow_jobs.runs_on_values(job)
                self.assertIn(USERNS, labels)
                self.assertIn("ubuntu-24.04", labels)

    def test_the_detector_tells_the_routes_apart(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "a.yml").write_text(
                "on: push\njobs:\n"
                "  bare:\n    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux' }}\n"
                "    steps:\n      - run: bwrap --unshare-all --ro-bind / / true\n"
                "  shared:\n    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                "fromJSON('[\"cmux-linux\",\"cmux-has-netem\"]') }}\n"
                "    steps:\n      - run: bwrap --unshare-all --ro-bind / / true\n"
                "  vm:\n    runs-on: cmux-has-netem\n    steps:\n      - run: bwrap --unshare-all --ro-bind / / true\n"
                "  matrix:\n    strategy:\n      matrix:\n        include:\n          - runner: cmux-linux\n"
                "    runs-on: ${{ matrix.runner }}\n    steps:\n      - run: |\n          set -e\n"
                "          bwrap --ro-bind / / true\n"
                "  nobwrap:\n    runs-on: cmux-linux\n    steps:\n      - run: sudo apt-get install -y bubblewrap\n",
                encoding="utf-8")
            self.assertEqual(violations(root), ["a.yml#bare", "a.yml#shared", "a.yml#matrix"])


if __name__ == "__main__":
    unittest.main()
