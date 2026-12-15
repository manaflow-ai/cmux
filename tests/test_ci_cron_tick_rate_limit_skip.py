"""A 20-minute dispatch tick skips, not fails, when GitHub refuses it for the rate limit.

The 2026-11-29 04:29Z perf cron tick (run 46225044997) went red when both the cmux-bot and
github.token hours were spent and the reset sat past GH_BUDGET_WAIT_MAX_SECONDS; the next tick
did the same work. Any other failure still fails the job.
"""
import json
import pathlib
import subprocess
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOWS = [
    ROOT / ".github/workflows/cmux-next-perf-cron-dispatch.yml",
    ROOT / ".github/workflows/cloud-vm-image-roll-tick-dispatch.yml",
]
BUDGET_JS = ROOT / "scripts/ci/gh_budget_wait.cjs"

HARNESS = r"""
const script = %s;
const failure = %s;
const out = { warnings: [], notices: [] };
const core = { warning: (m) => out.warnings.push(m), notice: (m) => out.notices.push(m), error: () => {} };
const refuse = async () => { const e = new Error(failure.message); e.status = failure.status; e.response = { headers: failure.headers }; throw e; };
const github = { hook: { wrap() {} }, rest: { actions: { listWorkflowRuns: refuse, createWorkflowDispatch: refuse } } };
const context = { repo: { owner: 'manaflow-ai', repo: 'cmux' } };
const fn = new (Object.getPrototypeOf(async function () {}).constructor)('github', 'core', 'context', 'getOctokit', 'require', 'process', script);
fn(github, core, context, () => github, require, process)
  .then(() => { console.log(JSON.stringify({ ok: true, ...out })); })
  .catch((e) => { console.log(JSON.stringify({ ok: false, error: e.message, ...out })); });
"""


def tick_script(path):
    doc = yaml.safe_load(path.read_text())
    for job in doc["jobs"].values():
        for step in job["steps"]:
            if "createWorkflowDispatch" in step.get("with", {}).get("script", ""):
                return step["with"]["script"]
    raise AssertionError(f"{path.name}: no dispatch script")


def run(script, failure, budget_js=True):
    env = {"PATH": "/usr/bin:/bin:/usr/local/bin"}
    if budget_js:
        env["GH_BUDGET_WAIT_JS"] = str(BUDGET_JS)
    src = HARNESS % (json.dumps(script), json.dumps(failure))
    done = subprocess.run(["node", "-e", src], capture_output=True, text=True, env=env, timeout=30)
    assert done.returncode == 0, done.stderr
    return json.loads(done.stdout.strip().splitlines()[-1])


RATE = {"status": 403, "message": "API rate limit exceeded for installation ID 1", "headers": {"x-ratelimit-remaining": "0"}}
OTHER = {"status": 404, "message": "Not Found", "headers": {}}


class CronTickRateLimitSkip(unittest.TestCase):
    def test_rate_limit_skips_the_tick(self):
        for path in WORKFLOWS:
            for budget_js in (True, False):
                with self.subTest(workflow=path.name, budget_js=budget_js):
                    result = run(tick_script(path), RATE, budget_js)
                    self.assertTrue(result["ok"], result)
                    self.assertTrue(any("tick skipped" in w for w in result["warnings"]), result)

    def test_other_failures_still_fail(self):
        for path in WORKFLOWS:
            with self.subTest(workflow=path.name):
                result = run(tick_script(path), OTHER)
                self.assertFalse(result["ok"], result)


# Run 49070981179 (2026-12-13 05:18Z, main) went red with "Cannot read properties of undefined (reading 'id')":
# GitHub's list of queued rolls answered total_count > 0 with an empty workflow_runs page. A roll counted as
# queued is still left alone (a dispatch now would replace it); the tick only must not crash on the missing run.
LISTING_HARNESS = r"""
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


def roll_tick_script():
    doc = yaml.safe_load(WORKFLOWS[1].read_text())
    for step in doc["jobs"]["dispatch"]["steps"]:
        script = step.get("with", {}).get("script", "")
        if "cloud-vm-image-roll.yml" in script and "createWorkflowDispatch" in script:
            return script
    raise AssertionError("no roll dispatch script")


def run_listing(listing):
    src = LISTING_HARNESS % (json.dumps(roll_tick_script()), json.dumps(listing))
    done = subprocess.run(["node", "-e", src], capture_output=True, text=True,
                          env={"PATH": "/usr/bin:/bin:/usr/local/bin"}, timeout=30)
    assert done.returncode == 0, done.stderr
    return json.loads(done.stdout.strip().splitlines()[-1])


class VmRollTickQueuedListing(unittest.TestCase):
    def test_count_without_runs_leaves_the_queued_roll(self):
        result = run_listing({"total_count": 1, "workflow_runs": []})
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["dispatched"], 0, result)

    def test_listed_queued_roll_is_named(self):
        result = run_listing({"total_count": 1, "workflow_runs": [{"id": 42}]})
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["dispatched"], 0, result)
        self.assertTrue(any("42" in n for n in result["notices"]), result)

    def test_nothing_queued_dispatches(self):
        result = run_listing({"total_count": 0, "workflow_runs": []})
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["dispatched"], 1, result)


if __name__ == "__main__":
    unittest.main()
