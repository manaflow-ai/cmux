"""The Cloud VM image roll tick survives a queued listing whose count and page disagree.

Run 49070981179 (2026-12-13 05:18Z, main) went red with "Cannot read properties of undefined
(reading 'id')": GitHub's list of queued runs answered total_count > 0 with an empty
workflow_runs page. A roll counted as queued is still left alone (a dispatch now would replace
it); the tick only must not crash on the missing run.
"""
import json
import pathlib
import subprocess
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cloud-vm-image-roll-tick-dispatch.yml"

HARNESS = r"""
const script = %s;
const listing = %s;
const out = { warnings: [], notices: [], dispatched: 0 };
const core = { warning: (m) => out.warnings.push(m), notice: (m) => out.notices.push(m), error: () => {} };
const github = { hook: { wrap() {} }, rest: { actions: {
  listWorkflowRuns: async () => ({ data: listing }),
  createWorkflowDispatch: async () => { out.dispatched += 1; },
} } };
const context = { repo: { owner: 'manaflow-ai', repo: 'cmux' } };
const fn = new (Object.getPrototypeOf(async function () {}).constructor)('github', 'core', 'context', 'getOctokit', 'require', 'process', script);
fn(github, core, context, () => github, require, process)
  .then(() => { console.log(JSON.stringify({ ok: true, ...out })); })
  .catch((e) => { console.log(JSON.stringify({ ok: false, error: e.message, ...out })); });
"""


def tick_script():
    doc = yaml.safe_load(WORKFLOW.read_text())
    for step in doc["jobs"]["dispatch"]["steps"]:
        script = step.get("with", {}).get("script", "")
        if "cloud-vm-image-roll.yml" in script and "createWorkflowDispatch" in script:
            return script
    raise AssertionError("no roll dispatch script")


def run(listing):
    src = HARNESS % (json.dumps(tick_script()), json.dumps(listing))
    done = subprocess.run(["node", "-e", src], capture_output=True, text=True,
                          env={"PATH": "/usr/bin:/bin:/usr/local/bin"}, timeout=30)
    assert done.returncode == 0, done.stderr
    return json.loads(done.stdout.strip().splitlines()[-1])


class VmRollTickQueuedListing(unittest.TestCase):
    def test_count_without_runs_leaves_the_queued_roll(self):
        result = run({"total_count": 1, "workflow_runs": []})
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["dispatched"], 0, result)

    def test_listed_queued_roll_is_named(self):
        result = run({"total_count": 1, "workflow_runs": [{"id": 42}]})
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["dispatched"], 0, result)
        self.assertTrue(any("42" in n for n in result["notices"]), result)

    def test_nothing_queued_dispatches(self):
        result = run({"total_count": 0, "workflow_runs": []})
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["dispatched"], 1, result)


if __name__ == "__main__":
    unittest.main()
