"""A workflow_run wake takes a cmux-need-secret runner only when it has something to do.

cmux-need-secret runners are credentialed one-job VMs, and on 2026-12-10 the label held 612 queued jobs with the
oldest 64 min old. Two sources of it were wakes that did nothing on a credentialed runner:

- cmux-next-pr-autofix-push.yml looked up its repair run's patch inside the credentialed `push` job: 67 of the 612,
  and of 30 sampled finished jobs none pushed. The lookup needs only GITHUB_TOKEN, so it is the `probe` job on the
  rented gate label, and `push` runs only when the probe found a patch for the pull request's current head.
- ci-owned-pool-rescue.yml's overlay (#79313, tests/test_ci_owned_pool_rescue_overlay_gate.py).

The class test: every job of a workflow_run workflow that runs on cmux-need-secret carries an `if`, so a wake that
has nothing to do skips it instead of queueing on the label.
"""
from __future__ import annotations

import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
LABEL = "cmux-need-secret"
# Ungated on purpose, each with its reason: every wake of these does work, and each wakes a few times a day
# (0 of the 612 queued jobs on 2026-12-10 10:15Z).
EVERY_WAKE_WORKS = {
    "cmux-tui-release-delivery.yml: delivery": "release delivery: each finished release-binaries run is delivered",
    "merge-group-fail-fast.yml: watch": "its source workflow runs only for merge groups; each wake watches one",
}


def job_blocks(text: str) -> dict[str, str]:
    jobs = text.split("\njobs:\n", 1)[1]
    out: dict[str, str] = {}
    for m in re.finditer(r"^  ([A-Za-z0-9_-]+):\n((?:(?:    .*)?\n|(?:\s*#.*)\n)*)", jobs, re.M):
        out[m.group(1)] = m.group(2)
    return out


def field(block: str, name: str) -> str | None:
    m = re.search(rf"^    {name}:(.*)$", block, re.M)
    return m.group(1).strip() if m else None


def wakes_on_workflow_run(text: str) -> bool:
    head = text.split("\njobs:\n", 1)[0]
    return re.search(r"^  workflow_run:", head, re.M) is not None


class NeedSecretNoopGate(unittest.TestCase):
    def test_autofix_push_takes_a_credentialed_runner_only_for_a_patch(self) -> None:
        jobs = job_blocks((WORKFLOWS / "cmux-next-pr-autofix-push.yml").read_text())
        self.assertIn("probe", jobs)
        probe, push = jobs["probe"], jobs["push"]
        self.assertNotIn(LABEL, field(probe, "runs-on") or "")
        self.assertNotIn("secrets.", probe)
        self.assertIsNone(field(probe, "environment"))
        self.assertIn("made no repairs", probe)
        # A first attempt never repairs (the repair job needs run_attempt > 1), so it never wakes the probe.
        self.assertIn("github.event.workflow_run.run_attempt > 1", probe)
        self.assertEqual(field(push, "needs"), "probe")
        self.assertEqual(field(push, "if"), "needs.probe.outputs.push == 'true'")
        self.assertIn(LABEL, field(push, "runs-on") or "")
        self.assertNotIn("steps.pr.outputs", push)

    def test_workflow_run_wakes_never_queue_an_ungated_need_secret_job(self) -> None:
        bad = []
        for path in sorted(WORKFLOWS.glob("*.yml")):
            text = path.read_text()
            if "\njobs:\n" not in text or not wakes_on_workflow_run(text):
                continue
            for name, block in job_blocks(text).items():
                key = f"{path.name}: {name}"
                if LABEL in (field(block, "runs-on") or "") and not field(block, "if") and key not in EVERY_WAKE_WORKS:
                    bad.append(key)
        self.assertEqual(bad, [], "a workflow_run wake queues a cmux-need-secret job with no if")


if __name__ == "__main__":
    unittest.main()
