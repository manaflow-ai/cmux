#!/usr/bin/env python3
"""A cmux-linux job that submits a fleet step needs `id-token: write`.

The cmux-linux label runs jobs in containers on owned servers. Those containers
hold no secret, and their traffic reaches the build controller as the host. The
controller refuses a submit by host identity alone (403). The job's own
credential is the run's GitHub Actions OIDC token: the controller's client sends the refused submit again by the public route with it.
Without `id-token: write` on the job there is no token. Swift packages on Linux
went red on feat-cmux-next that way (run 48427537717).

So every job whose runs-on can be cmux-linux and whose steps run
`ci-client.py run` must have `id-token: write` in its effective permissions.
Write scopes go on the job (test_ci_workflow_permissions_are_job_scoped.py).

The RFD 0030 packed controller slot (`cmux-ctl-linux-x64`, a container on an owned server too) holds only thin
fleet clients (tests/test_ci_gateway_jobs_on_linux.py), which submit through a wrapper around the fetched client, so
every job there needs the same grant (#78954: cef shim compile 403 "admitted by tag:macbuilder alone").

Run with workflow files as arguments to check only those files.
"""

from __future__ import annotations

import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
SUBMIT = re.compile(r'ci-client\.py"?\s+run\b')
PACKED_SLOT = "cmux-ctl-linux-x64"

# These packed-slot jobs are control-plane checks. They run repository-local
# validation on the controller pool and do not submit work to the fleet. Keep
# them out of the OIDC requirement while requiring the grant for every packed
# job that actually invokes a fleet client.
PACKED_CONTROL_JOBS = frozenset({
    "ci.yml#fast-guards",
    "ci.yml#linux-preflight",
    "ci.yml#static-preflight",
    "cmux-next-guards.yml#ios-placeholder-bounds",
    "cmux-next-guards.yml#spec-checks",
    "cmux-next-guards.yml#workflow-start-lint",
    "gallery-health.yml#plan",
    "ios-reliability-matrix.yml#scope",
    "swift-acpmux-protocol.yml#check",
    "swift-acpmux-protocol.yml#ratchet",
    "web-validation.yml#changes",
    "workflow-file-lint.yml#lint",
})


def problems(path: Path) -> list[str]:
    document = _safe_load_yaml(path.read_text(encoding="utf-8")) or {}
    if not isinstance(document, dict):
        return []
    top = document.get("permissions")
    found = []
    for name, job in (document.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        runs_on = str(job.get("runs-on", ""))
        packed = PACKED_SLOT in runs_on
        if packed and f"{path.name}#{name}" in PACKED_CONTROL_JOBS:
            continue
        if not packed and "cmux-linux" not in runs_on:
            continue
        runs = "\n".join(str(s.get("run", "")) for s in job.get("steps") or [] if isinstance(s, dict))
        if not packed and not SUBMIT.search(runs):
            continue
        permissions = job.get("permissions", top)
        if permissions == "write-all" or (isinstance(permissions, dict) and permissions.get("id-token") == "write"):
            continue
        found.append(f"{path.name}: job {name} submits a fleet step from cmux-linux without `id-token: write`; "
                     "add it to the job's permissions (the controller refuses a submit by host identity alone)")
    return found


class LinuxControllerJobsOIDCTest(unittest.TestCase):
    def test_every_workflow(self):
        failures = [p for path in sorted(WORKFLOWS.glob("*.y*ml")) for p in problems(path)]
        self.assertEqual(failures, [])

    def check(self, text: str) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "w.yml"
            path.write_text(text)
            return problems(path)

    def test_a_submit_without_oidc_is_caught(self):
        self.assertEqual(len(self.check(
            'permissions: {contents: read}\njobs:\n  a:\n    runs-on: cmux-linux\n'
            '    steps:\n      - run: python3 "$client/ci-client.py" run --class light\n')), 1)

    def test_a_packed_slot_client_without_oidc_is_caught(self):
        self.assertEqual(len(self.check(
            'permissions: {contents: read}\njobs:\n  a:\n    runs-on: cmux-ctl-linux-x64\n    container: ubuntu:24.04\n'
            '    steps:\n      - run: $client run --class light --script x.sh\n')), 1)

    def test_job_oidc_passes_and_reads_are_not_submits(self):
        self.assertEqual(self.check(
            'jobs:\n  a:\n    runs-on: cmux-linux\n    permissions: {contents: read, id-token: write}\n'
            '    steps:\n      - run: python3 "$client/ci-client.py" run --class light\n'
            '  b:\n    runs-on: cmux-linux\n    steps:\n      - run: python3 "$client/ci-client.py" status\n'
            '  c:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: python3 ci-client.py run\n'), [])


if __name__ == "__main__":
    if len(sys.argv) > 1:
        out = [p for arg in sys.argv[1:] for p in problems(Path(arg))]
        print("\n".join(out))
        sys.exit(1 if out else 0)
    unittest.main()
