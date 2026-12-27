#!/usr/bin/env python3
"""bwrap jobs ask for a host with user namespaces, and the one-job VMs stay with the jobs that need a VM.

bwrap needs an unprivileged user namespace. Plain `cmux-linux` also starts on container runners that have none, and
there the job's own probe fails before any test runs: `bwrap: No permissions to create new namespace`
(cmux-tui-sdks.yml `code-mode MCP cancellation`, job 150870094249 of run 49047622890). The `cmux-need-l` hosts allow
them: cmux-tui-spec.yml's acpmux tests probed bwrap there in 42 of 42 runs (2026-12-25).

Only the few one-job VMs carry `cmux-has-netem`, and the Cloud deploys wait for the same ones: on 2026-12-25 a staging
deploy waited 75 minutes for one. VM_JOBS names each job that may ask for them, and why.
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
VM = "cmux-has-netem"
USERNS = ("cmux-need-l", VM)
# WORKFLOW#JOB: what it needs of a one-job VM. A job that only wants bubblewrap asks for cmux-need-l.
DOCKER = "wrangler's container build runs Docker Buildx"
STAGING = "holds the staging credential, so it runs where the staging deploy does; started by hand"
FALLBACK = "the owned route while CI_OVERFLOW_LINUX is off"
VM_JOBS = {
    "backend.yml#preview": DOCKER,
    "backend.yml#deploy-staging": DOCKER,
    "backend.yml#deploy-development": DOCKER,
    "backend.yml#promote-production": DOCKER,
    "backend.yml#chief-off-production": DOCKER,
    "backend.yml#deploy-production": DOCKER,
    "backend.yml#staging-address": STAGING,
    "backend.yml#staging-address-check": STAGING,
    "billing.yml#billing": "its database runs in Docker",
    "cloud-journey-pr.yml#journey": "a journey on a clean machine of its own",
    "cloud-journey-pr.yml#seed": "a journey on a clean machine of its own",
    "migrate-journey-pr.yml#migrate": "a journey on a clean machine of its own",
    "screen-share-drop-gate.yml#drop-gate": "tc netem in a network namespace",
    "cmux-tui.yml#test": "bwrap, and a build that takes 40 min on cmux-need-l and 21 to 25 here: its limit is 90",
    "backend.yml#test": FALLBACK,
    "cmux-tui-sdks.yml#code-mode": FALLBACK,
    "ci-web.yml#web-db-migrations": FALLBACK,
    "cloud-vm-guest-install.yml#guest-install": FALLBACK,
    "cmux-next-base-autofix.yml#package-dump": FALLBACK,
    "cmux-projection-publish.yml#build": FALLBACK,
    "release-rails.yml#rails": FALLBACK,
    "web-validation.yml#database": FALLBACK,
}
# The overflow runner allows user namespaces; the owned route after it asks for a VM that does.
OVERFLOWS = re.compile(r"\|\| vars\.CI_OVERFLOW_LINUX \|\| fromJSON\('\[\"cmux-linux\",\"cmux-has-netem\"\]'\) }}$")
BWRAP = re.compile(r"(^|[\s;&|(`$])bwrap\s")


def runs_bwrap(job: dict) -> bool:
    return any(BWRAP.search(str(s.get("run", ""))) for s in job.get("steps") or [] if isinstance(s, dict))


def violations(directory: Path) -> list[str]:
    docs = {p.name: workflow_jobs.document(p) or {} for p in sorted(directory.glob("*.y*ml"))}
    tree = workflow_jobs.Workflows(docs)
    out = []
    for name, doc in docs.items():
        for job_id, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict) or "runs-on" not in job or not runs_bwrap(job):
                continue
            cells = workflow_jobs.runs_on_label_cells(job, name, tree)
            if cells is None:
                out.append(f"{name}#{job_id}: runs-on unresolved")
                continue
            for cell in cells:
                text = " ".join(cell)
                # A label list is one cell; a string runs-on is one expression whose literal branches are the routes.
                labels, _ = workflow_jobs.runs_on_values({"runs-on": text}, name, tree)
                if OWNED in labels and not OVERFLOWS.search(text):
                    out.append(f"{name}#{job_id}")
                    break
    return out


def vm_jobs(directory: Path) -> set[str]:
    """WORKFLOW#JOB of every job whose runs-on, or the matrix it reads, names the one-job VM label."""
    out = set()
    for path in sorted(directory.glob("*.y*ml")):
        for job_id, job in ((workflow_jobs.document(path) or {}).get("jobs") or {}).items():
            if isinstance(job, dict) and VM in f"{job.get('runs-on')} {(job.get('strategy') or {}).get('matrix')}":
                out.add(f"{path.name}#{job_id}")
    return out


class BwrapJobsAskUserns(unittest.TestCase):
    def test_only_the_listed_jobs_ask_for_the_one_job_vms(self):
        asks = vm_jobs(ROOT / ".github" / "workflows")
        self.assertEqual(sorted(asks - set(VM_JOBS)), [], f"the Cloud deploys wait for these VMs: ask for {USERNS[0]}, "
                                                          "or say in VM_JOBS what the job needs of a VM")
        self.assertEqual(sorted(set(VM_JOBS) - asks), [], "no longer asks for a VM: drop its VM_JOBS line")

    def test_bwrap_jobs_leave_the_shared_linux_pool(self):
        workflows = ROOT / ".github" / "workflows"
        self.assertEqual(violations(workflows), [], f"ask for {USERNS[0]}: its hosts allow bwrap")

    def test_owned_bwrap_routes_allow_user_namespaces(self):
        for name, job_id in (("cmux-tui.yml", "test"), ("cmux-tui-sdks.yml", "code-mode")):
            with self.subTest(workflow=name, job=job_id):
                job = workflow_jobs.document(ROOT / ".github" / "workflows" / name)["jobs"][job_id]
                labels, _ = workflow_jobs.runs_on_values(job)
                self.assertTrue(set(USERNS) & set(labels), labels)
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
                "  overflows:\n    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                "vars.CI_OVERFLOW_LINUX || fromJSON('[\"cmux-linux\",\"cmux-has-netem\"]') }}\n"
                "    steps:\n      - run: bwrap --unshare-all --ro-bind / / true\n"
                "  overflows_to_any:\n    runs-on: ${{ vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}\n"
                "    steps:\n      - run: bwrap --unshare-all --ro-bind / / true\n"
                "  vm:\n    runs-on: cmux-has-netem\n    steps:\n      - run: bwrap --unshare-all --ro-bind / / true\n"
                "  matrix:\n    strategy:\n      matrix:\n        include:\n          - runner: cmux-linux\n"
                "    runs-on: ${{ matrix.runner }}\n    steps:\n      - run: |\n          set -e\n"
                "          bwrap --ro-bind / / true\n"
                "  nobwrap:\n    runs-on: cmux-linux\n    steps:\n      - run: sudo apt-get install -y bubblewrap\n",
                encoding="utf-8")
            self.assertEqual(violations(root), ["a.yml#bare", "a.yml#shared", "a.yml#overflows_to_any", "a.yml#matrix"])
            self.assertEqual(vm_jobs(root), {"a.yml#shared", "a.yml#overflows", "a.yml#vm"})


if __name__ == "__main__":
    unittest.main()
