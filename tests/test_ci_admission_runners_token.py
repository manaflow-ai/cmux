#!/usr/bin/env python3
"""A token that lists the runners for admission also reads the org's glaeda-minis runner group.

2026-12-11: the overflow probe minted RUNNER_ADMISSION_RUNNERS_TOKEN with administration read only. Listing the
glaeda-minis group 403'd ("the routing App needs the organization permission Self-hosted runners: read"), so
expected_wait.py fell back to CI_OWNED_POOL_SLOTS and published 60 slots for a gui label with one online runner,
counting runners on reserved hosts as free; jobs queued there for hours before overflow served them.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
FED = re.compile(r"RUNNER_ADMISSION_RUNNERS_TOKEN:\s*\$\{\{\s*steps\.([\w-]+)\.outputs\.token\s*\}\}")


def step_block(text: str, step_id: str) -> str | None:
    """The workflow step whose `id:` is step_id, from its `- name:`/`- uses:` line to the next step."""
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if re.fullmatch(rf"\s*id:\s*{re.escape(step_id)}\s*", line):
            start = i
            while start > 0 and not re.match(r"\s*- ", lines[start]):
                start -= 1
            indent = len(lines[start]) - len(lines[start].lstrip())
            end = i + 1
            while end < len(lines) and not (re.match(r"\s*- ", lines[end])
                                            and len(lines[end]) - len(lines[end].lstrip()) <= indent):
                end += 1
            return "\n".join(lines[start:end])
    return None


def offenders(workflows: Path = WORKFLOWS) -> list[str]:
    found = []
    for path in sorted(workflows.glob("*.y*ml")):
        text = path.read_text()
        for step_id in sorted(set(FED.findall(text))):
            block = step_block(text, step_id)
            if block is None or not re.search(r"permission-organization-self-hosted-runners:\s*(read|write)", block):
                found.append(f"{path.name}: step {step_id}")
    return found


class AdmissionRunnersToken(unittest.TestCase):
    def test_every_admission_runners_token_reads_the_org_runner_group(self):
        self.assertEqual(offenders(), [], "mint these with permission-organization-self-hosted-runners: read")

    def test_the_check_catches_a_mint_without_it(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / "probe.yml"
            body = ("jobs:\n  a:\n    steps:\n      - name: Mint\n        id: runners-token\n        uses: ./x\n"
                    "        with:\n          permission-administration: read\n{extra}"
                    "      - name: Use\n        env:\n"
                    "          RUNNER_ADMISSION_RUNNERS_TOKEN: ${{{{ steps.runners-token.outputs.token }}}}\n")
            wf.write_text(body.format(extra=""))
            self.assertEqual(offenders(Path(d)), ["probe.yml: step runners-token"])
            wf.write_text(body.format(extra="          permission-organization-self-hosted-runners: read\n"))
            self.assertEqual(offenders(Path(d)), [])


if __name__ == "__main__":
    unittest.main()
