"""No workflow runs a repo script before the job has the repo.

Owned Macs and reused runners start a job with an empty workdir (`*clean-owned-workdir`, the runner hook's
workspace reset), so a step that runs scripts/ci/... or .publish-tooling/... before any checkout exits 127.
Job 148891249476 (2026-12-10, nightly-next-one) failed that way and took every always() step after it down.
A job has the repo after a checkout step (an action or a step named for it, such as the fleet-mirror
checkout) or after a step that fetches the scripts itself; a step that tests for the file first is fine.
Why: docs/ci/nightly-workflow-notes/2026-12-10-publish-nightly-tooling-before-select.md
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
WORKFLOWS = sorted((ROOT / ".github/workflows").glob("*.y*ml"))
_PATH = r'"?(?:\$\{?GITHUB_WORKSPACE\}?/)?(?:\./)?((?:scripts/ci|\.publish-tooling/scripts/ci|\$\{?PUBLISH_TOOLING\}?/scripts/ci)/[\w./-]+)'
INVOKE = re.compile(
    r"(?:^|[;&|(!{]|\bthen|\bdo|\belse|\$\()\s*(?:\w+=\S+\s+)*(?:timeout\s+\S+\s+)?"
    r"(?:bash|sh|python3?|node|source|\.|exec)\s+(?:-\S+\s+)*" + _PATH
    + r"|(?:^|[;&|(]|\bthen|\bdo)\s*(?:\w+=\S+\s+)*\./(scripts/ci/[\w./-]+)",
    re.M,
)
FETCHES_SCRIPTS = re.compile(r"mkdir -p \"?(?:\./)?scripts/ci|-o \"?(?:\./)?scripts/ci/")


def gives_the_repo(step: dict) -> bool:
    uses = str(step.get("uses") or "")
    name = str(step.get("name") or "")
    if "checkout" in uses or "mirror" in uses or re.search(r"checkout|mirror", name, re.I):
        return True
    return bool(FETCHES_SCRIPTS.search(str(step.get("run") or "")))


def scripts_before_checkout(workflow: dict) -> list[str]:
    found = []
    for name, job in (workflow.get("jobs") or {}).items():
        for i, step in enumerate((job or {}).get("steps") or []):
            if gives_the_repo(step):
                break
            run = "\n".join(l for l in str(step.get("run") or "").splitlines() if not l.lstrip().startswith("#"))
            for m in INVOKE.finditer(run):
                script = m.group(1) or m.group(2)
                if re.search(r"\[\[? -[fex] [^]]*" + re.escape(script.rsplit("/", 1)[-1]), run):
                    continue
                found.append(f"{name}: step {i} {step.get('name')!r} runs {script} before any checkout")
                break
    return found


class ScriptsBeforeCheckout(unittest.TestCase):
    def test_decide_sparse_checkout_includes_the_node_pin_script(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text()) or {}
        steps = workflow["jobs"]["decide"]["steps"]
        checkout = next(step for step in steps if step.get("name") == "Check out the NEXT decision helper")
        sparse = str((checkout.get("with") or {}).get("sparse-checkout") or "")
        self.assertIn("/scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh", sparse)
        read_pins = next(step for step in steps if step.get("name") == "Read the Node pins")
        self.assertIn("inline-01-read-the-node-pins.sh", str(read_pins.get("run") or ""))

    def test_nightly_source_adoption_uses_the_checked_out_tooling(self) -> None:
        workflow = (ROOT / ".github/workflows/nightly.yml").read_text()
        self.assertIn(
            'run: bash "$PUBLISH_TOOLING/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"',
            workflow,
        )

    def test_detector_catches_a_script_before_checkout(self) -> None:
        wf = {"jobs": {"a": {"steps": [{"name": "Select", "run": "bash .publish-tooling/scripts/ci/x.sh"},
                                       {"uses": "actions/checkout@v6"}]}}}
        self.assertEqual(len(scripts_before_checkout(wf)), 1)

    def test_a_mention_is_not_a_run(self) -> None:
        wf = {"jobs": {"a": {"steps": [{"run": "# scripts/ci/needs_verdict.py rule, copied\necho scripts/ci/x.py"}]}}}
        self.assertEqual(scripts_before_checkout(wf), [])

    def test_a_guarded_step_passes(self) -> None:
        wf = {"jobs": {"a": {"steps": [{"run": "if [ -f scripts/ci/c.sh ]; then bash scripts/ci/c.sh; fi"}]}}}
        self.assertEqual(scripts_before_checkout(wf), [])

    def test_every_workflow(self) -> None:
        self.assertTrue(WORKFLOWS)
        for path in WORKFLOWS:
            with self.subTest(path=path.name):
                self.assertEqual(scripts_before_checkout(yaml.safe_load(path.read_text()) or {}), [])


if __name__ == "__main__":
    unittest.main()
