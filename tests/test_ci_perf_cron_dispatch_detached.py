"""The perf cron's 20-minute timer does not count a long Linux part's own run as a tick.

Since cmux#68987 a Linux part whose job may run for hours (infinite-items: 280 minutes) measures in a
run of its own of cmux-next-perf-budgets.yml, titled `perf cron Linux part at <sha>`, outside the
tick's concurrency group. The dispatcher started no tick while any run of that workflow was queued or
in progress, so one such part would have stopped the timer for as long as it ran.
"""
import json
import pathlib
import subprocess
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-perf-cron-dispatch.yml"

HARNESS = r"""
const script = %s;
const listings = %s;
const out = { notices: [], dispatched: [], asked: [] };
const core = { warning: () => {}, notice: (m) => out.notices.push(m), error: () => {} };
const github = { rest: { actions: {
  listWorkflowRuns: async (q) => { out.asked.push(q); const runs = listings[q.status] || []; const total = (listings.total || {})[q.status]; return { data: { total_count: total === undefined ? runs.length : total, workflow_runs: runs } }; },
  createWorkflowDispatch: async (q) => { out.dispatched.push(q); },
} } };
const context = { repo: { owner: 'manaflow-ai', repo: 'cmux' } };
const fn = new (Object.getPrototypeOf(async function () {}).constructor)('github', 'core', 'context', 'getOctokit', 'require', 'process', script);
fn(github, core, context, () => github, require, process)
  .then(() => { console.log(JSON.stringify({ ok: true, ...out })); })
  .catch((e) => { console.log(JSON.stringify({ ok: false, error: e.message, ...out })); });
"""

TICK = {"id": 1, "display_title": "cmux-next perf cron"}
PART = {"id": 2, "display_title": "perf cron Linux part at 67c573b99d02ce2373af0941d8bcb7f3bdaa2003"}
PART_2 = {"id": 3, "display_title": "perf cron Linux part at 1b98b2293bfd0000000000000000000000000000"}


def tick_script():
    doc = yaml.safe_load(WORKFLOW.read_text())
    for job in doc["jobs"].values():
        for step in job["steps"]:
            if "createWorkflowDispatch" in step.get("with", {}).get("script", ""):
                return step["with"]["script"]
    raise AssertionError("no dispatch script")


def run(listings):
    src = HARNESS % (json.dumps(tick_script()), json.dumps(listings))
    done = subprocess.run(["node", "-e", src], capture_output=True, text=True, env={"PATH": "/usr/bin:/bin:/usr/local/bin"}, timeout=30)
    assert done.returncode == 0, done.stderr
    return json.loads(done.stdout.strip().splitlines()[-1])


class PerfCronDispatchDetachedPart(unittest.TestCase):
    def test_no_run_starts_a_tick(self):
        result = run({})
        self.assertTrue(result["ok"], result)
        self.assertEqual(len(result["dispatched"]), 1, result)
        self.assertEqual(result["dispatched"][0]["ref"], "refs/heads/feat-cmux-next")

    def test_a_queued_or_running_tick_starts_nothing(self):
        for status in ("queued", "in_progress"):
            with self.subTest(status=status):
                result = run({status: [TICK]})
                self.assertTrue(result["ok"], result)
                self.assertEqual(result["dispatched"], [], result)
                self.assertTrue(any("already" in n and "run 1" in n for n in result["notices"]), result)

    def test_a_long_linux_parts_own_run_does_not_stop_the_timer(self):
        for status in ("queued", "in_progress"):
            with self.subTest(status=status):
                result = run({status: [PART, PART_2]})
                self.assertTrue(result["ok"], result)
                self.assertEqual(len(result["dispatched"]), 1, result)
                self.assertTrue(any("not counted as a tick" in n for n in result["notices"]), result)

    def test_a_tick_beside_a_parts_run_still_starts_nothing(self):
        result = run({"in_progress": [PART, TICK]})
        self.assertEqual(result["dispatched"], [], result)
        result = run({"in_progress": [PART], "queued": [TICK]})
        self.assertEqual(result["dispatched"], [], result)

    def test_a_listing_longer_than_its_page_starts_nothing(self):
        # Every listed run is a part's own, but more exist than the page holds: one of those may be a tick.
        result = run({"in_progress": [PART], "total": {"in_progress": 40}})
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["dispatched"], [], result)

    def test_a_run_with_no_title_counts_as_a_tick(self):
        result = run({"queued": [{"id": 9}]})
        self.assertEqual(result["dispatched"], [], result)


if __name__ == "__main__":
    unittest.main()
