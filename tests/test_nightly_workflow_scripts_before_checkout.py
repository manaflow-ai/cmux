"""No nightly job runs a repo script before its first checkout.

Owned Macs start a job with an empty workdir (`*clean-owned-workdir`, the glaeda hook's workspace reset), so a
step that runs scripts/ci/... or .publish-tooling/... before any checkout exits 127. Job 148891249476
(2026-12-10, nightly-next-one) failed that way and took every always() step after it down with it.
Why: docs/ci/nightly-workflow-notes/2026-12-10-publish-nightly-tooling-before-select.md
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = [ROOT / ".github/workflows/nightly.yml"]
SCRIPT = re.compile(r"(?:\./)?(?:scripts/ci/[\w./-]+|\.publish-tooling/[\w./-]+|\$\{?PUBLISH_TOOLING\}?/[\w./-]+)")
GUARD = re.compile(r"\[ -[fe] ")


def is_checkout(step: dict) -> bool:
    uses = str(step.get("uses") or "")
    if "actions/checkout" in uses or "mirror-checkout" in uses:
        return True
    return bool(step.get("uses")) and bool(re.search(r"checkout|mirror", str(step.get("name") or ""), re.I))


def scripts_before_checkout(workflow: dict) -> list[str]:
    found = []
    for name, job in (workflow.get("jobs") or {}).items():
        for i, step in enumerate(job.get("steps") or []):
            if is_checkout(step):
                break
            run = str(step.get("run") or "")
            refs = SCRIPT.findall(run)
            if refs and not GUARD.search(run):
                found.append(f"{name}: step {i} {step.get('name')!r} runs {refs[0]} before any checkout")
    return found


class ScriptsBeforeCheckout(unittest.TestCase):
    def test_detector_catches_a_script_before_checkout(self) -> None:
        wf = {"jobs": {"a": {"steps": [{"name": "Select", "run": "bash .publish-tooling/scripts/ci/x.sh"},
                                       {"uses": "actions/checkout@v6"}]}}}
        self.assertEqual(len(scripts_before_checkout(wf)), 1)

    def test_a_guarded_step_passes(self) -> None:
        wf = {"jobs": {"a": {"steps": [{"run": 'if [ -f scripts/ci/c.sh ]; then bash scripts/ci/c.sh; fi'}]}}}
        self.assertEqual(scripts_before_checkout(wf), [])

    def test_nightly_workflows(self) -> None:
        for path in WORKFLOWS:
            with self.subTest(path=path.name):
                self.assertEqual(scripts_before_checkout(yaml.safe_load(path.read_text())), [])


if __name__ == "__main__":
    unittest.main()
