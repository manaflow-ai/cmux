#!/usr/bin/env python3
"""A cmux-linux job that submits a fleet step needs `id-token: write`.

The cmux-linux label runs jobs in containers on owned servers. Those containers
hold no secret, and their traffic reaches the build controller as the host. The
controller answers a submit from such a host with 403 ("admitted by tag:macbuilder
alone"). The job's own credential is the run's GitHub Actions OIDC token: the
controller's client sends the refused submit again by the public route with it.
Without `id-token: write` on the job there is no token. Swift packages on Linux
went red on feat-cmux-next that way, on ovh-4 and ovh-5 (run 48427537717).

So every job whose runs-on can be cmux-linux and whose steps run
`ci-client.py run` must have `id-token: write` in its effective permissions.
Write scopes go on the job (test_ci_workflow_permissions_are_job_scoped.py).

Run with workflow files as arguments to check only those files.
"""

from __future__ import annotations

import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
SUBMIT = re.compile(r'ci-client\.py"?\s+run\b')


def problems(path: Path) -> list[str]:
    document = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    if not isinstance(document, dict):
        return []
    top = document.get("permissions")
    found = []
    for name, job in (document.get("jobs") or {}).items():
        if not isinstance(job, dict) or "cmux-linux" not in str(job.get("runs-on", "")):
            continue
        runs = "\n".join(str(s.get("run", "")) for s in job.get("steps") or [] if isinstance(s, dict))
        if not SUBMIT.search(runs):
            continue
        permissions = job.get("permissions", top)
        if permissions == "write-all" or (isinstance(permissions, dict) and permissions.get("id-token") == "write"):
            continue
        found.append(f"{path.name}: job {name} submits a fleet step from cmux-linux without `id-token: write`; "
                     "add it to the job's permissions (the controller refuses an owned server's container by tailnet)")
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
