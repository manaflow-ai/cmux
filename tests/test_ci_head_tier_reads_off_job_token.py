#!/usr/bin/env python3
"""Every step that runs scripts/ci/head_tier.py on the job token reads on a pool App first.

2026-12-10 the repository's GITHUB_TOKEN hour (5,000 calls, shared by every workflow) ran dry at 11:21Z, 18 minutes
after its reset, and the nightly's "Take the prebuilt app" waited 1,503 s on it. ci.yml's `changes` job ran
head_tier.py on github.token alone: 8 calls a job (combined status, check-run pages) times 117 jobs in that window.
pr-router.yml's route step already read on a pool token first. This holds that for every caller: a step whose run
invokes head_tier.py with GH_TOKEN set to the job token also sets CI_ROUTER_READ_FIRST (head_tier.READ_FIRST_VAR)
to something other than the job token. Pattern: cmuxterm-hq docs/handbook/unfloored-spender-drains-installation.md.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
JOB_TOKEN = re.compile(r"GH_TOKEN: \$\{\{ *(github\.token|secrets\.GITHUB_TOKEN) *\}\}\s*$", re.M)
READ_FIRST = re.compile(r"CI_ROUTER_READ_FIRST: (.+)$", re.M)


def steps(text: str):
    """(name, body) of each step: its `- name:` line and every deeper-indented line after it."""
    lines = text.splitlines()
    for i, line in enumerate(lines):
        m = re.match(r"( *)- name: (.*)$", line)
        if not m:
            continue
        indent = len(m.group(1))
        body = [line]
        for nxt in lines[i + 1:]:
            if nxt.strip() and len(nxt) - len(nxt.lstrip(" ")) <= indent:
                break
            body.append(nxt)
        yield m.group(2).strip(), "\n".join(body)


def offenders(text: str) -> list[str]:
    out = []
    for name, body in steps(text):
        if "head_tier.py" not in body.split("run:", 1)[-1] or "run:" not in body:
            continue
        if not JOB_TOKEN.search(body):
            continue
        first = READ_FIRST.search(body)
        if not first or "github.token" in first.group(1) or "GITHUB_TOKEN" in first.group(1):
            out.append(name)
    return out


class HeadTierReadsOffJobTokenTest(unittest.TestCase):
    def test_every_head_tier_step_on_the_job_token_reads_on_a_pool_app_first(self):
        callers = 0
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            text = wf.read_text()
            for name, body in steps(text):
                if "run:" in body and "head_tier.py" in body.split("run:", 1)[-1]:
                    callers += 1
            with self.subTest(workflow=wf.name):
                self.assertEqual(offenders(text), [], f"{wf.name}: head_tier.py reads on the shared job token alone")
        self.assertGreaterEqual(callers, 1)

    def test_ci_tier_step_takes_the_pool_pick(self):
        text = (WORKFLOWS / "ci.yml").read_text()
        self.assertIn("id: tier-read-token", text)
        self.assertIn("CI_ROUTER_READ_FIRST: ${{ steps.tier-read-token.outputs.token }}", text)

    def test_the_detector_flags_a_job_token_only_caller(self):
        bad = "steps:\n      - name: Tier\n        env:\n          GH_TOKEN: ${{ github.token }}\n        run: python3 scripts/ci/head_tier.py\n"
        self.assertEqual(offenders(bad), ["Tier"])
        good = bad.replace("        run:", "          CI_ROUTER_READ_FIRST: ${{ steps.t.outputs.token }}\n        run:")
        self.assertEqual(offenders(good), [])


if __name__ == "__main__":
    unittest.main()
