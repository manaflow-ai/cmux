"""The perf cron dispatcher starts its 20-minute tick while a long Linux part runs in a run of its own.

cmux#24569: the cron's ticks are one concurrency group, and a tick held open by a long Linux part (run 46320186896,
2026-11-29 22:52Z, infinite-items) asked the controller for its Mac build once and never again, so no Mac row was
measured. cmux#68987 moves such a part into a run of its own of the same workflow, named "perf cron Linux part at
<sha>". The dispatcher counted any queued or running run of the workflow as a tick, so that run would have stopped
every tick for up to 280 minutes.
"""
import json
import pathlib
import os
import subprocess
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-perf-cron-dispatch.yml"

HARNESS = r"""
const script = %s;
const runs = %s;
const out = { notices: [], dispatched: 0, lists: [] };
const core = { warning: () => {}, notice: (m) => out.notices.push(m), error: () => {} };
const github = { hook: { wrap() {} }, rest: { actions: {
  listWorkflowRuns: async (q) => {
    out.lists.push({ status: q.status, per_page: q.per_page, branch: q.branch });
    const all = runs[q.status] || [];
    return { data: { total_count: all.length, workflow_runs: all.slice(0, q.per_page) } };
  },
  createWorkflowDispatch: async (q) => { out.dispatched += 1; out.ref = q.ref; },
} } };
const context = { repo: { owner: 'manaflow-ai', repo: 'cmux' } };
const fn = new (Object.getPrototypeOf(async function () {}).constructor)('github', 'core', 'context', 'getOctokit', 'require', 'process', script);
fn(github, core, context, () => github, require, process)
  .then(() => { console.log(JSON.stringify({ ok: true, ...out })); })
  .catch((e) => { console.log(JSON.stringify({ ok: false, error: e.message, ...out })); });
"""

TICK = {"id": 46320186896, "display_title": "cmux-next perf cron"}
OLD_TICK = {"id": 46316498124, "display_title": "cmux-next perf budgets"}
PART = {"id": 46400000001, "display_title": "perf cron Linux part at 1b98b2293bfdb05d6249eab6f4449f4c74478f56"}


def tick_script():
    doc = yaml.safe_load(WORKFLOW.read_text())
    for job in doc["jobs"].values():
        for step in job["steps"]:
            if "createWorkflowDispatch" in step.get("with", {}).get("script", ""):
                return step["with"]["script"]
    raise AssertionError("no dispatch script")


def run(runs):
    src = HARNESS % (json.dumps(tick_script()), json.dumps(runs))
    done = subprocess.run(["node", "-e", src], capture_output=True, text=True,
                          env={"PATH": os.environ.get("PATH", "/usr/bin:/bin:/usr/local/bin")}, timeout=30)
    assert done.returncode == 0, done.stderr
    out = json.loads(done.stdout.strip().splitlines()[-1])
    assert out["ok"], out
    return out


class PerfCronDispatchPartRuns(unittest.TestCase):
    def test_no_run_starts_a_tick(self):
        out = run({})
        self.assertEqual(out["dispatched"], 1)
        self.assertEqual(out["ref"], "refs/heads/feat-cmux-next")

    def test_a_running_or_queued_tick_starts_nothing(self):
        for status in ("queued", "in_progress"):
            for tick in (TICK, OLD_TICK, {"id": 1}):
                with self.subTest(status=status, tick=tick):
                    out = run({status: [tick]})
                    self.assertEqual(out["dispatched"], 0)
                    self.assertIn(str(tick["id"]), out["notices"][0])

    def test_a_parts_own_run_does_not_stop_the_tick(self):
        for runs in ({"in_progress": [PART]}, {"queued": [PART]}, {"queued": [PART], "in_progress": [PART, PART]}):
            with self.subTest(runs=runs):
                self.assertEqual(run(runs)["dispatched"], 1)

    def test_a_tick_behind_part_runs_is_seen(self):
        out = run({"in_progress": [PART, PART, PART, PART, PART, PART, TICK]})
        self.assertEqual(out["dispatched"], 0)
        self.assertIn(str(TICK["id"]), out["notices"][0])

    def test_more_part_runs_than_a_page_starts_nothing(self):
        out = run({"in_progress": [PART] * 101})
        self.assertEqual(out["dispatched"], 0)
        self.assertIn("more than one page", out["notices"][0])

    def test_the_lists_are_of_feat_cmux_next(self):
        out = run({})
        self.assertEqual([(q["status"], q["branch"]) for q in out["lists"]],
                         [("queued", "feat-cmux-next"), ("in_progress", "feat-cmux-next")])


if __name__ == "__main__":
    unittest.main()
