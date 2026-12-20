#!/usr/bin/env python3
"""No workflow asks for cmux-has-netem on the GCP pool label.

The GCP pool (cmux-fleet-linux-x64 + cmux-has-netem) runs no VMs, so a job naming that pair waited 85 minutes with no
runner. Docker and netem jobs ask for the owned jailed-VM route, cmux-linux + cmux-has-netem.
Leo: "IDLE CAPACITY IS WASTED CAPACITY".
Run: python3 tests/test_ci_netem_route_owned.py
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
DEAD = "cmux-fleet-linux-x64"
NETEM = "cmux-has-netem"
# A label list on one line: a flow list [a, b] or a fromJSON('["a","b"]') literal.
LIST = re.compile(r"\[[^\[\]]*\]")


def dead_pairs(root: Path = ROOT) -> list[str]:
    out = []
    for f in sorted((root / ".github" / "workflows").glob("*.y*ml")):
        for n, line in enumerate(f.read_text(encoding="utf-8").splitlines(), 1):
            code = line.split(" #", 1)[0]
            if code.lstrip().startswith("#"):
                continue
            for item in LIST.findall(code):
                labels = {x.strip(" \"'") for x in item[1:-1].split(",")}
                if DEAD in labels and NETEM in labels:
                    out.append(f".github/workflows/{f.name}:{n}")
    return out


class NetemRouteOwned(unittest.TestCase):
    def test_serial_backend_deploys_reserve_the_vm_for_vm_jobs(self):
        # A runner advertising cmux-linux as well can take an ordinary job before the deploy.
        workflow = ROOT / ".github" / "workflows" / "backend.yml"
        jobs = _safe_load_yaml(workflow.read_text(encoding="utf-8"))["jobs"]
        expected = (
            "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
            "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name "
            "!= github.repository && 'ubuntu-24.04' || 'cmux-has-netem' }}"
        )
        for job in ("deploy-development", "deploy-staging"):
            with self.subTest(job=job):
                self.assertEqual(jobs[job]["runs-on"], expected)

    def test_no_workflow_asks_netem_on_the_gcp_pool_label(self):
        self.assertEqual(dead_pairs(), [], f"ask for [cmux-linux, {NETEM}] (the owned jailed-VM route), not {DEAD}")

    def test_the_detector_sees_both_list_forms(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / ".github" / "workflows"
            wf.mkdir(parents=True)
            (wf / "a.yml").write_text("jobs:\n  a:\n    runs-on: [cmux-fleet-linux-x64, cmux-has-netem]\n"
                                      "  b:\n    runs-on: ${{ fromJSON(\'[\"cmux-fleet-linux-x64\",\"cmux-has-netem\"]\') }}\n"
                                      "  c:\n    runs-on: [cmux-linux, cmux-has-netem]\n")
            self.assertEqual(dead_pairs(Path(d)), [".github/workflows/a.yml:3", ".github/workflows/a.yml:5"])


if __name__ == "__main__":
    unittest.main()
