#!/usr/bin/env python3
"""cmux-next-tip-swift-suite-dispatch.yml batches the Swift suite on the feat-cmux-next tip.

A feat-cmux-next push skips the CmuxNext Swift suite, so a base red there stayed invisible for a
day (2026-10-21). Every 30 minutes the dispatcher may ask cmux-next.yml for one tip_swift_suite run:
never while one is in flight or started in the last 25 minutes, never again on a tip with a
swift-test verdict, a retry (three runs per tip at most) when a run gave none, and on a new tip only
when the diff since the last green (else the newest red) reaches swift-test (the router step), or
there is no usable base. Every verdict is read from the swift-test job. A Swift suite run takes
first the test suites whose files changed since the newest tip suite verdict (input
tip_priority_suites): on 2026-12-02 three suites merged that morning had run nowhere by evening.

Runs scripts/ci/tip_swift_suite_plan.js under node with a stubbed GitHub API.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-tip-swift-suite-dispatch.yml"
PLAN = ROOT / "scripts/ci/tip_swift_suite_plan.js"
TIP = "f" * 40
NOW = 1_800_000_000_000  # ms
MIN = 60_000

failures = []


def check(ok, message):
    if not ok:
        failures.append(message)


text = WORKFLOW.read_text()
schedule = re.findall(r'^    - cron: "([^"]+)"$', text, re.MULTILINE)
check(schedule == ["11,41 * * * *"], f"the dispatcher must tick every 30 minutes off the hour, got {schedule}")
check("cancel-in-progress: false" in text, "a tick must never cancel another")
# 10 minutes of work plus the GitHub API wait cap (GH_BUDGET_WAIT_MAX_SECONDS 900), still under the 30-minute tick.
check("timeout-minutes: 25" in text, "a tick is one short job")
check("statuses:" not in text, "the dispatcher takes no statuses grant")
check("--event pull_request" in text and "tip/scripts/ci/cmux_next_route.py" in text,
      "the change filter must be cmux-next's own router on the tip, not a second path list")
check("steps.plan.outputs.action == 'dispatch' || steps.route.outputs.reached == 'true'" in text,
      "the dispatch must follow the plan or the router's verdict for the suite's tier")
check(re.search(r"matrix:\n\s+suite: \[swift, daemon\]", text) is not None,
      "the Swift and daemon suites each get a matrix leg")
check('sed -n "s/^${SUITE}=//p"' in text, "the router verdict read is the suite's own tier (swift= or daemon=)")
check(text.count("SUITE: ${{ matrix.suite }}") == 3, "the plan, router and dispatch steps all take the leg's suite")
check("core.setOutput('since', p.since || '');" in text and "SINCE: ${{ steps.plan.outputs.since }}" in text
      and "dispatch({ github, context, suite, core, tip, since })" in text
      and "const { TIP: tip, SINCE: since, SUITE: suite } = process.env;" in text,
      "the dispatch step must hand the plan's tip and newest verdict commit to dispatch()")
# The router on feat-cmux-next emits both tier lines the legs read (a pull_request event routes per path).
# The since is the newest run whose "Run package tests" step ran: the step must still be cmux-next.yml's.
next_workflow = subprocess.run(["git", "-C", str(ROOT), "show", "origin/feat-cmux-next:.github/workflows/cmux-next.yml"],
                               capture_output=True, text=True).stdout
if next_workflow:
    check(re.search(r"\n +- name: Run package tests\b", next_workflow) is not None,
          "feat-cmux-next's swift test job must still have the \"Run package tests\" step the since reads")
route_text = subprocess.run(["git", "-C", str(ROOT), "show", "origin/feat-cmux-next:scripts/ci/cmux_next_route.py"],
                            capture_output=True, text=True).stdout
if route_text:
    for key in ("swift", "daemon"):
        check(f'"{key}": flag(result.{key})' in route_text,
              f"feat-cmux-next's router must print {key}= for the {key} leg to read")

HARNESS = r"""
const fixture = JSON.parse(require('fs').readFileSync(process.argv[2], 'utf8'));
const { plan, dispatch } = require(process.argv[3]);
const calls = [];
let refReads = 0;
let runReads = 0;
const github = { rest: {
  // The plan reads the head first, dispatch() again just before its compare: successive reads take `heads` in turn.
  git: { getRef: async () => {
    const heads = fixture.heads || [];
    const sha = heads.length ? heads[Math.min(refReads++, heads.length - 1)] : fixture.tip;
    calls.push(['head', sha]);
    if (sha === 'throw') { const e = new Error('Server Error'); e.status = 502; throw e; }
    return { data: { object: { sha } } };
  } },
  repos: { compareCommitsWithBasehead: async (args) => {
    calls.push(['compare', args.basehead]);
    const base = args.basehead.split('...')[0];
    const by = (fixture.ahead_by_from || {})[base] ?? fixture.ahead_by ?? 1;
    if ((fixture.compare_throws || []).includes(base)) { const e = new Error('Server Error'); e.status = 502; throw e; }
    return { data: { status: fixture.compare || 'ahead', ahead_by: by, files: (fixture.files_from || {})[base] || [] } };
  } },
  actions: {
    listWorkflowRuns: async (args) => {
      calls.push(['list', args.workflow_id, args.event, args.branch]);
      const runs = runReads++ === 0 ? fixture.runs : (fixture.dispatchRuns || fixture.runs);
      return { data: { workflow_runs: runs } };
    },
    listJobsForWorkflowRun: async (args) => {
      calls.push(['jobs', args.run_id]);
      return { data: { jobs: fixture.jobs[String(args.run_id)] || [] } };
    },
    createWorkflowDispatch: async (args) => {
      calls.push(['dispatch', args.workflow_id, args.ref, args.inputs]);
      if (fixture.refuse) { const e = new Error(fixture.refuse); e.status = 422; throw e; }
      // feat-cmux-next's cmux-next.yml before it declares an input: GitHub's 422.
      for (const name of fixture.undeclared || []) {
        if (name in args.inputs) {
          const e = new Error(`Unexpected inputs provided: ["${name}"]`); e.status = 422; throw e;
        }
      }
    },
  },
} };
const context = { repo: { owner: 'o', repo: 'r' } };
const core = { warning: (m) => calls.push(['warning', m]), notice: (m) => calls.push(['notice', m]) };
(async () => {
  // HQ's dispatcher plans with its own plan, then calls this dispatch() with no tip and no since.
  const p = fixture.no_since ? { action: 'dispatch', reason: "HQ's plan" }
    : await plan({ github, context, now: fixture.now, suite: fixture.suite });
  let sent = null;
  let thrown = null;
  // The workflow dispatches on the plan's word, or on a route plan once the router says the tier is reached.
  if (p.action === 'dispatch' || (p.action === 'route' && fixture.reached)) {
    try {
        sent = fixture.no_since ? await dispatch({ github, context, suite: fixture.suite, core, now: fixture.now })
        : await dispatch({ github, context, suite: fixture.suite, core, now: fixture.now, tip: p.tip, since: p.since });
    } catch (e) { thrown = e.message; }
  }
  console.log(JSON.stringify({ plan: p, calls, sent, thrown }));
})().catch((e) => { console.error(e); process.exit(1); });
"""

_ids = iter(range(1000, 100000))


def tip_run(sha, status="completed", conclusion="failure", age_min=60, title=None, head_sha=None):
    return {"id": next(_ids), "head_sha": head_sha or sha, "status": status, "conclusion": conclusion,
            "name": "cmux-next", "display_title": title or f"cmux-next tip Swift suite · {sha}",
            "created_at_ms": NOW - age_min * MIN}


def daemon_run(sha, conclusion="failure", age_min=60, head_sha=None, status="completed"):
    return tip_run(sha, status, conclusion, age_min, title=f"cmux-next tip daemon suite · {sha}", head_sha=head_sha)


def daemon_job(conclusion, failed_step=None):
    steps = [{"name": "Set up job", "conclusion": "success"}]
    if failed_step:
        steps.append({"name": failed_step, "conclusion": "failure"})
    return [{"name": "cmux-next path routing", "status": "completed", "conclusion": "success", "steps": []},
            {"name": "cmux-next daemon tests", "status": "completed", "conclusion": conclusion, "steps": steps}]


def swift_job(conclusion, failed_step=None):
    steps = [{"name": "Set up job", "conclusion": "success"}]
    if conclusion == "success":  # a passing job ran its package tests
        steps.append({"name": "Run package tests (changed suites first, then selected targets)", "conclusion": "success"})
    if failed_step:
        steps.append({"name": failed_step, "conclusion": "failure"})
    return [{"name": "cmux-next checks (god files)", "status": "completed", "conclusion": "cancelled", "steps": []},
            {"name": "cmux-next swift test", "status": "completed", "conclusion": conclusion, "steps": steps}]


def run(runs, jobs=None, compare="ahead", suite=None, ahead_by=1, refuse=False, ahead_by_from=None,
        files_from=None, reached=False, undeclared=None, compare_throws=None, heads=None, no_since=False,
        dispatch_runs=None):
    from datetime import datetime, timezone
    all_runs = list(runs) + [r for r in (dispatch_runs or []) if r not in runs]
    for r in all_runs:
        if "created_at_ms" in r:
            r["created_at"] = datetime.fromtimestamp(r.pop("created_at_ms") / 1000, timezone.utc).isoformat().replace("+00:00", "Z")
    jobs = dict(jobs or {})
    for r in runs:  # a successful run's suite job passed unless the case says otherwise
        if r["conclusion"] == "success":
            jobs.setdefault(r["id"], daemon_job("success") if suite == "daemon" else swift_job("success"))
    fixture = {"tip": TIP, "now": NOW, "runs": runs, "compare": compare, "suite": suite, "ahead_by": ahead_by,
               "ahead_by_from": ahead_by_from or {},
               "refuse": refuse, "jobs": {str(k): v for k, v in jobs.items()},
               "files_from": files_from or {}, "reached": reached, "undeclared": undeclared or [],
               "compare_throws": compare_throws or [], "heads": heads or [], "no_since": no_since,
               "dispatchRuns": dispatch_runs if dispatch_runs is not None else runs}
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "fixture.json").write_text(json.dumps(fixture))
        (Path(tmp) / "run.js").write_text(HARNESS)
        result = subprocess.run(["node", str(Path(tmp) / "run.js"), str(Path(tmp) / "fixture.json"), str(PLAN)],
                                capture_output=True, text=True)
    if result.returncode != 0:
        failures.append(f"the plan failed:\n{result.stderr}")
        return {"action": "error"}, []
    out = json.loads(result.stdout.strip().splitlines()[-1])
    return out["plan"], out["calls"] + [["sent", out["sent"]], ["thrown", out["thrown"]]]


def dispatched(calls):
    return [c for c in calls if c[0] == "dispatch"]


if not shutil.which("node"):
    sys.exit("FAIL: node is required")

# Execute the workflow's actual github-script steps and gh_budget_wait hook. The workflow credential's
# refusal reproduces run 47882560350: its reset is beyond the 900-second wait budget. No HTTP calls are made.
QUOTA_HARNESS = r"""
const fixture = JSON.parse(require('fs').readFileSync(process.argv[2], 'utf8'));
const job = fixture.job;
const steps = {
  'cmux-bot-token': {outputs: {token: fixture.appToken}},
  'app-spend': {outputs: {low: fixture.appLow}},
  'job-floor': {outputs: {held: fixture.jobDry ? 'true' : 'false'}},
  plan: {outputs: {}}, route: {outputs: {}},
};
const calls = [];
const context = {repo: {owner: 'manaflow-ai', repo: 'cmux'}, token: 'job'};
const matrix = {suite: fixture.suite};
const evaluate = (raw) => {
  if (typeof raw !== 'string') return raw;
  const expr = raw.startsWith('${{') ? raw.slice(3, -2) : raw;
  const code = expr.replace(/steps\.([\w-]+)/g, (_, name) => `steps[${JSON.stringify(name)}]`);
  return new Function('steps', 'github', 'matrix', `return (${code});`)(steps, context, matrix);
};
function client(token) {
  let wrap;
  const api = {
    hook: {wrap: (_name, fn) => { wrap = fn; }},
    request: async (options) => {
      const respond = async (opts) => {
        calls.push([token, opts.method, opts.url]);
        if ((token === 'job' && fixture.jobDry) || (token === 'app' && fixture.appDry)) {
          const error = new Error('API rate limit exceeded for installation');
          error.status = 403;
          error.response = {headers: {'x-ratelimit-remaining': '0',
            'x-ratelimit-reset': String(Math.floor(Date.now() / 1000) + 1007)}};
          throw error;
        }
        const data = opts.url === 'ref' ? {object: {sha: 'f'.repeat(40)}} : {workflow_runs: []};
        return {status: opts.method === 'POST' ? 204 : 200, data};
      };
      return wrap ? wrap(respond, options) : respond(options);
    },
  };
  api.rest = {
    git: {getRef: async () => api.request({method: 'GET', url: 'ref'})},
    actions: {
      listWorkflowRuns: async () => api.request({method: 'GET', url: 'runs'}),
      createWorkflowDispatch: async () => api.request({method: 'POST', url: 'dispatch'}),
    },
  };
  return api;
}
process.env.GITHUB_WORKSPACE = fixture.workspace;
process.env.RUNNER_TEMP = fixture.workspace;
process.env.GH_BUDGET_WAIT_JS = fixture.budget;
process.env.GH_BUDGET_WAIT_MAX_SECONDS = job.env.GH_BUDGET_WAIT_MAX_SECONDS;
process.env.GH_BUDGET_WAIT_SPREAD_SECONDS = '0';
process.env.API_CALL_LOG = 'off';
(async () => {
  let completed = false;
  let error = '';
  try {
    for (const name of ['Plan this tick', "Dispatch the tip's suite"]) {
      const step = job.steps.find((candidate) => candidate.name === name);
      if (step.if && !evaluate(step.if)) continue;
      for (const [key, value] of Object.entries(step.env || {})) {
        process.env[key] = value.startsWith('${{') ? String(evaluate(value) || '') : value;
      }
      const core = {notice() {}, warning() {}, error() {},
        setOutput: (key, value) => { steps[step.id || 'dispatch'].outputs[key] = value; }};
      const token = step.with['github-token'] ? evaluate(step.with['github-token']) : 'job';
      const execute = new (Object.getPrototypeOf(async function () {}).constructor)(
        'github', 'context', 'core', 'getOctokit', 'require', step.with.script);
      await execute(client(token), context, core, client, require);
    }
    completed = true;
  } catch (failure) { error = failure.message; }
  console.log(JSON.stringify({completed, error, calls,
    dispatched: completed && calls.some(([, method, url]) => method === 'POST' && url === 'dispatch')}));
})();
"""


def quota_tick(workflow, suite, app_token="app", app_low="false", job_dry=True, app_dry=False):
    with tempfile.TemporaryDirectory() as tmp:
        workspace = Path(tmp)
        # Both layouts use real repository modules, including the wait hook. Only the API is stubbed.
        (workspace / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
        (workspace / ".gh-budget-tooling").symlink_to(ROOT, target_is_directory=True)
        fixture = {"job": yaml.safe_load(workflow)["jobs"]["dispatch"], "suite": suite,
                   "appToken": app_token, "appLow": app_low, "jobDry": job_dry, "appDry": app_dry,
                   "workspace": tmp, "budget": str(ROOT / "scripts/ci/gh_budget_wait.cjs")}
        (workspace / "fixture.json").write_text(json.dumps(fixture))
        (workspace / "tick.cjs").write_text(QUOTA_HARNESS)
        done = subprocess.run(["node", str(workspace / "tick.cjs"), str(workspace / "fixture.json")],
                              capture_output=True, text=True, timeout=15, check=True)
        return json.loads(done.stdout.strip().splitlines()[-1])


quota_ref = os.environ.get("TIP_SUITE_QUOTA_REF")
quota_workflow = subprocess.check_output(["git", "show", f"{quota_ref}:{WORKFLOW.relative_to(ROOT)}"], text=True,
                                         cwd=ROOT) if quota_ref else text
quota_results = [quota_tick(quota_workflow, suite) for suite in ("swift", "daemon")]
quota_failures = sum(not result["dispatched"] for result in quota_results)
print(f"quota replay: {quota_failures}/{len(quota_results)} failed ticks with the workflow credential exhausted")
for suite, result in zip(("swift", "daemon"), quota_results):
    check(result["dispatched"], f"{suite} must dispatch using the App while the workflow credential is exhausted: {result}")

if "--quota-replay" in sys.argv:
    sys.exit(bool(quota_failures))

for suite in ("swift", "daemon"):
    for app_token, app_low in (("", "false"), ("app", "true")):
        result = quota_tick(text, suite, app_token=app_token, app_low=app_low, job_dry=False)
        check(result["dispatched"] and all(call[0] == "job" for call in result["calls"]),
              f"{suite} uses the workflow credential when the App is unavailable or below its floor: {result}")
    result = quota_tick(text, suite, app_token="", job_dry=True)
    check(not result["completed"] and "rate limit" in result["error"],
          f"{suite} must fail when its only credential is exhausted: {result}")
    result = quota_tick(text, suite, job_dry=False, app_dry=True)
    check(not result["completed"] and any(call[0] == "job" for call in result["calls"])
          and result["calls"][-1] == ["app", "POST", "dispatch"],
          f"{suite} can read on the spare credential, while a refused dispatch write remains a failure: {result}")

GREEN = "a" * 40

# No tip suite run at all: dispatch, fully qualified, tip_swift_suite only.
p, calls = run([])
check(dispatched(calls) == [["dispatch", "cmux-next.yml", "refs/heads/feat-cmux-next", {"tip_swift_suite": "true"}]],
      f"with no green run the tip must get one Swift suite run, got {dispatched(calls)}")
check(["list", "cmux-next.yml", "workflow_dispatch", "feat-cmux-next"] in calls,
      "the plan must read cmux-next.yml's dispatches on feat-cmux-next")

# Cadence: a run in flight (any sha) or one created in the last 25 minutes skips the tick.
for status in ("in_progress", "queued", "waiting"):
    p, calls = run([tip_run(GREEN, status, None, age_min=90)])
    check(p["action"] == "skip" and not dispatched(calls), f"a {status} run must skip the tick, got {p}")
# A run in flight past the stale bound whose suite job no runner took (run 45040477313 sat queued
# for hours and held every tick) is stale: the tick goes on and the reason names it.
for st in ("queued", "in_progress"):
    q = tip_run(GREEN, st, None, age_min=240)
    p, calls = run([q], jobs={q["id"]: [{"name": "cmux-next swift test", "status": "queued", "conclusion": None, "steps": []}]})
    check(p["action"] == "dispatch" and str(q["id"]) in p["reason"] and "stale" in p["reason"],
          f"a {st} run whose swift test sat queued 4 h must not hold the tick, got {p}")
q = tip_run(GREEN, "queued", None, age_min=240)
p, calls = run([q])
check(p["action"] == "dispatch" and str(q["id"]) in p["reason"], f"a 4 h queued run with no jobs is stale, got {p}")
q = daemon_run(GREEN, status="queued", conclusion=None, age_min=240)
p, calls = run([q], jobs={q["id"]: [{"name": "cmux-next daemon tests", "status": "queued", "conclusion": None, "steps": []}]},
               suite="daemon")
check(p["action"] == "dispatch" and str(q["id"]) in p["reason"], f"a stale daemon run must not hold the daemon tick, got {p}")
# Under the bound, or once a runner took the suite job, the run is in flight and holds the tick.
q = tip_run(GREEN, "queued", None, age_min=30)
p, calls = run([q], jobs={q["id"]: [{"name": "cmux-next swift test", "status": "queued", "conclusion": None, "steps": []}]})
check(p["action"] == "skip", f"a run queued 30 minutes still holds the tick, got {p}")
q = tip_run(GREEN, "in_progress", None, age_min=240)
p, calls = run([q], jobs={q["id"]: [{"name": "cmux-next swift test", "status": "in_progress", "conclusion": None, "steps": []}]})
check(p["action"] == "skip", f"a long run whose swift test is running still holds the tick, got {p}")
# A stale run on the tip is a no-verdict attempt: retried, still capped at three per tip.
q = tip_run(TIP, "queued", None, age_min=240)
p, calls = run([q])
check(p["action"] == "dispatch" and "retry" in p["reason"], f"a stale run on the tip is retried, got {p}")
p, calls = run([tip_run(GREEN, conclusion="success", age_min=20)])
check(p["action"] == "skip", f"a run created 20 minutes ago must skip the tick, got {p}")
p, calls = run([tip_run(GREEN, conclusion="success", age_min=26)])
check(p["action"] == "route", f"a run created 26 minutes ago must not hold back a 30-minute tick, got {p}")

# A concurrent dispatcher can create the exact-head run after plan() reads no runs. The admission read
# drops this duplicate while an older no-verdict run remains eligible for plan()'s retry cap.
concurrent = tip_run(TIP, conclusion=None, age_min=1)
p, calls = run([], dispatch_runs=[concurrent])
check(p["action"] == "dispatch" and not dispatched(calls) and any(c[0] == "notice" and "already covers" in c[1] for c in calls),
      f"a recent exact-head run appearing before dispatch must suppress the duplicate, got {p}, {calls}")

# Change filter: a new tip with a green ancestor goes to the router with that green.
p, calls = run([tip_run(GREEN, conclusion="success")])
check(p == {"action": "route", "reason": p.get("reason"), "tip": TIP, "base": GREEN, "since": GREEN, "suite": "swift"},
      f"a new tip with a green ancestor must be routed from that green, got {p}")
check(["compare", f"{GREEN}...{TIP}"] in calls, "the ancestry check is one compare from the green to the tip")
check(not dispatched(calls), "the plan must not dispatch before the router says swift test is reached")
# A green that is not an ancestor (force push): dispatch.
p, calls = run([tip_run(GREEN, conclusion="success")], compare="diverged")
check(p["action"] == "dispatch", f"a green that is not an ancestor must dispatch, got {p}")
# The last green is the newest run whose swift-test passed, even when the run itself was red.
red, green_job = tip_run("b" * 40, age_min=40), tip_run("c" * 40, age_min=50)
p, calls = run([red, green_job, tip_run(GREEN, conclusion="success", age_min=70)],
               jobs={red["id"]: swift_job("failure", "Run package tests (changed suites first, then selected targets)"),
                     green_job["id"]: swift_job("success")})
check(p["base"] == "c" * 40, f"the green must come from the swift-test job, not the run, got {p}")
# A successful run whose swift test was skipped tested nothing: not a verdict, not a green.
r = tip_run(TIP, conclusion="success")
p, calls = run([r], jobs={r["id"]: swift_job("skipped")})
check(p["action"] == "dispatch", f"a run whose swift test was skipped must be retried, got {p}")
r = tip_run(GREEN, conclusion="success")
p, calls = run([r], jobs={r["id"]: swift_job("skipped")})
check(p["action"] == "dispatch", f"a run whose swift test was skipped is no green, got {p}")
# No green: route from the newest red, so a red base is not re-run on a change swift test never sees.
reds = [tip_run(c * 40, age_min=40 + 30 * i) for i, c in enumerate("bcd")]
p, calls = run(reds, jobs={x["id"]: swift_job("failure", "Run package tests (changed suites first, then selected targets)") for x in reds})
check(p["action"] == "route" and p["base"] == "b" * 40, f"with no green the newest red is the base, got {p}")
# A no-verdict streak longer than the read budget, with a red inside it: route from that red, never
# a blind dispatch because the budget ran out.
streak = [tip_run(f"{i:x}".rjust(40, "1"), age_min=40 + 30 * i) for i in range(14)]
jobs = {x["id"]: swift_job("failure", "Set up runner") for x in streak}
jobs[streak[2]["id"]] = swift_job("failure", "Build package and tests")
p, calls = run(streak, jobs=jobs)
check(p["action"] == "route" and p["base"] == streak[2]["head_sha"], f"a red within the budget is the base, got {p}")
check(len([c for c in calls if c[0] == "jobs"]) <= 10, "a tick reads at most ten job lists")
# A DEV daily on the tip is not a tip suite run.
p, calls = run([tip_run(TIP, conclusion="success", title=f"cmux NEXT DEV daily · {TIP}")])
check(p["action"] == "dispatch", f"a DEV daily run must not stand in for the Swift suite, got {p}")

# Verdicts on the tip: pass or a test-step red is final.
p, calls = run([tip_run(TIP, conclusion="success")])
check(p["action"] == "skip", f"a green tip must not run again, got {p}")
r = tip_run(TIP)
p, calls = run([r], jobs={r["id"]: swift_job("failure", "Run package tests (changed suites first, then selected targets)")})
check(p["action"] == "skip", f"a tip whose tests failed has a verdict, got {p}")
r = tip_run(TIP)
p, calls = run([r], jobs={r["id"]: swift_job("failure", "Build package and tests")})
check(p["action"] == "skip", f"a tip whose test build failed has a verdict, got {p}")

# No verdict: retried on the next tick, three runs per tip at most.
r = tip_run(TIP)  # run 40451896807: swift test failed in "Set up runner" on a mini after a minute
p, calls = run([r], jobs={r["id"]: swift_job("failure", "Set up runner")})
check(p["action"] == "dispatch" and len(dispatched(calls)) == 1, f"a setup failure must be retried, got {p}")
r = tip_run(TIP, conclusion="cancelled")
p, calls = run([r], jobs={r["id"]: swift_job("cancelled")})
check(p["action"] == "dispatch", f"a cancelled run must be retried, got {p}")
r = tip_run(TIP)
p, calls = run([r], jobs={r["id"]: [{"name": "cmux-next path routing", "status": "completed", "conclusion": "failure", "steps": []}]})
check(p["action"] == "dispatch", f"a run whose swift test never ran must be retried, got {p}")
r1, r2 = tip_run(TIP, age_min=40), tip_run(TIP, age_min=80)
p, calls = run([r1, r2], jobs={r1["id"]: swift_job("failure", "Checkout"), r2["id"]: swift_job("failure", "Set up runner")})
check(p["action"] == "dispatch", f"a second no-verdict run must be retried once more, got {p}")
runs = [tip_run(TIP, age_min=40 * (i + 1)) for i in range(3)]
p, calls = run(runs, jobs={x["id"]: swift_job("failure", "Set up runner") for x in runs})
check(p["action"] == "skip" and not dispatched(calls), f"a tip with three no-verdict runs must not loop, got {p}")


# The daemon suite (2026-10-30, #27692: a feat-cmux-next push never runs daemon-test, so the base had no
# daemon-test verdict to compare a pull request's daemon red with).
p, calls = run([], suite="daemon")
check(dispatched(calls) == [["dispatch", "cmux-next.yml", "refs/heads/feat-cmux-next", {"tip_daemon_suite": "true"}]],
      f"with no daemon verdict the tip must get one daemon suite run, got {dispatched(calls)}")
# Its runs are its own: a Swift suite run on the tip is no daemon verdict, and the reverse.
p, calls = run([tip_run(TIP, conclusion="success")], suite="daemon")
check(p["action"] == "dispatch", f"a Swift suite run must not stand in for the daemon suite, got {p}")
p, calls = run([daemon_run(TIP, conclusion="success")])
check(p["action"] == "dispatch", f"a daemon suite run must not stand in for the Swift suite, got {p}")
# A same-tree run tests the recorded commit after the tip moved: the name, not head_sha, says which.
p, calls = run([daemon_run(TIP, conclusion="success", head_sha="9" * 40)], suite="daemon")
check(p["action"] == "skip", f"a same-tree daemon run of the tip is the tip's verdict, got {p}")
p, calls = run([daemon_run(GREEN, conclusion="success", head_sha=TIP)], suite="daemon")
check(p["action"] == "route" and p["base"] == GREEN, f"the daemon green is the commit its name tests, got {p}")
# The verdict comes from the daemon job; a skipped one is none (retried once past the deferred grace).
r = daemon_run(TIP, conclusion="success", age_min=100)
p, calls = run([r], jobs={r["id"]: daemon_job("skipped")}, suite="daemon")
check(p["action"] == "dispatch", f"a run whose daemon tests were skipped must be retried, got {p}")
r = daemon_run(TIP)
p, calls = run([r], jobs={r["id"]: daemon_job("failure", "Run the live-daemon suites")}, suite="daemon")
check(p["action"] == "skip", f"a tip whose live-daemon suites failed has a verdict, got {p}")
# Fresh base log: 20 landings past the last verdict dispatch whatever the router says; fewer route.
p, calls = run([daemon_run(GREEN, conclusion="success")], suite="daemon", ahead_by=20)
check(p["action"] == "dispatch", f"20 landings past the last daemon verdict must dispatch, got {p}")
p, calls = run([daemon_run(GREEN, conclusion="success")], suite="daemon", ahead_by=19)
check(p["action"] == "route", f"19 landings past the last daemon verdict go to the router, got {p}")
# The floor counts from the newest verdict, red included: a green 21 landings back and a red periodic
# run 1 landing back route on the router; the routing base stays the green.
RED = "b" * 40
red_run, green_run = daemon_run(RED, age_min=40), daemon_run(GREEN, conclusion="success", age_min=90)
p, calls = run([red_run, green_run], jobs={red_run["id"]: daemon_job("failure", "Run the live-daemon suites")},
               suite="daemon", ahead_by_from={GREEN: 21, RED: 1})
check(p["action"] == "route" and p["base"] == GREEN,
      f"a red verdict 1 landing back must hold the floor and route from the green, got {p}")
check(["compare", f"{RED}...{TIP}"] in calls, "the floor reads the distance from the newest verdict")
red_run, green_run = daemon_run(RED, age_min=40), daemon_run(GREEN, conclusion="success", age_min=90)
p, calls = run([red_run, green_run], jobs={red_run["id"]: daemon_job("failure", "Run the live-daemon suites")},
               suite="daemon", ahead_by_from={GREEN: 41, RED: 20})
check(p["action"] == "dispatch", f"20 landings past the newest (red) verdict must dispatch, got {p}")
p, calls = run([tip_run(GREEN, conclusion="success")], ahead_by=500)
check(p["action"] == "route", f"the Swift suite keeps routing on its tier alone, got {p}")
# Cadence per suite: a daemon run in flight holds only the daemon leg.
p, calls = run([daemon_run(GREEN, status="in_progress", conclusion=None, age_min=5)], suite="daemon")
check(p["action"] == "skip", f"a daemon run in flight must skip the daemon tick, got {p}")
p, calls = run([daemon_run(GREEN, status="in_progress", conclusion=None, age_min=5)])
check(p["action"] == "dispatch", f"a daemon run in flight must not hold the Swift tick, got {p}")
# Before feat-cmux-next's cmux-next.yml takes the input: a warning, not a red tick.
UNKNOWN = 'Unexpected inputs provided: ["tip_daemon_suite"]'
p, calls = run([], suite="daemon", refuse=UNKNOWN)
check(["sent", False] in calls and ["thrown", None] in calls and any(c[0] == "warning" for c in calls),
      f"a daemon dispatch refused for the unknown input must warn and report nothing sent, got {calls}")
# Any other 422 is a real failure, for the daemon leg and the Swift leg alike.
for suite, message in (("daemon", "No ref found for: refs/heads/feat-cmux-next"),
                       ("daemon", 'Unexpected inputs provided: ["something_else"]'),
                       (None, 'Unexpected inputs provided: ["tip_swift_suite"]')):
    p, calls = run([], suite=suite, refuse=message)
    check(["thrown", message] in calls and not any(c[0] == "warning" for c in calls),
          f"a {suite or 'swift'} dispatch refused with {message!r} must fail the tick, got {calls}")

# A daemon run whose tree was still publishing (daemon-test skipped) is pending until its same-tree
# run starts: never dispatched again meanwhile, so one sha gets one same-tree run.
r = daemon_run(TIP, conclusion="success", age_min=30)
p, calls = run([r], jobs={r["id"]: daemon_job("skipped")}, suite="daemon")
check(p["action"] == "skip" and not dispatched(calls), f"a deferred daemon run must not be re-dispatched, got {p}")
# Its same-tree run (named for the same sha, head_sha the moved tip) in flight holds the leg too.
r = daemon_run(TIP, conclusion="success", age_min=30)
p, calls = run([daemon_run(TIP, status="in_progress", conclusion=None, age_min=2, head_sha="9" * 40), r],
               jobs={r["id"]: daemon_job("skipped")}, suite="daemon")
check(p["action"] == "skip" and not dispatched(calls), f"a deferred run's same-tree run in flight must skip, got {p}")
# ...and its verdict, once in, is the tip's.
st = daemon_run(TIP, conclusion="failure", age_min=26, head_sha="9" * 40)
r2 = daemon_run(TIP, conclusion="success", age_min=80)
p, calls = run([st, r2], jobs={st["id"]: daemon_job("failure", "Run the live-daemon suites"),
                               r2["id"]: daemon_job("skipped")}, suite="daemon")
check(p["action"] == "skip" and "verdict" in p["reason"], f"the same-tree run's verdict must stand, got {p}")
# A deferred run past the grace whose same-tree run never came is a lost run: retried.
r = daemon_run(TIP, conclusion="success", age_min=100)
p, calls = run([r], jobs={r["id"]: daemon_job("skipped")}, suite="daemon")
check(p["action"] == "dispatch", f"a deferred run past the grace must be retried, got {p}")
# The Swift suite has no deferred state: a skipped swift test is retried at once (as before).
r = tip_run(TIP, conclusion="success", age_min=30)
p, calls = run([r], jobs={r["id"]: swift_job("skipped")})
check(p["action"] == "dispatch", f"a skipped Swift suite job is retried, got {p}")

# Changed suites first. The broad pass runs its largest shards first and spills what its deadline leaves; on
# 2026-12-02 NewTabSparePressureTests (#72970), RelaunchBeforeHomeEnsuredTests (#72958) and
# InTreePageWindowPlacementTests (#72948) merged in the morning and had run in no tip suite by evening. A Swift
# suite run names the CmuxNext test suites whose files changed since the newest tip suite verdict.
def priority_inputs(calls):
    return [c[3].get("tip_priority_suites") for c in dispatched(calls)]


VERDICT = "e" * 40
CHANGED = [
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/NewTabSparePressureTests.swift", "status": "added"},
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/RelaunchBeforeHomeEnsuredTests.swift", "status": "modified"},
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/InTreePageWindowPlacementTests.swift", "status": "renamed"},
    # An extension file runs its suite; a support file holds none.
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/PaneCommitMotionTests+Riding.swift", "status": "modified"},
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/Support/WindowFixture.swift", "status": "modified"},
    # A removed suite is gone; another package's tests and the sources are not this suite's to order.
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/RetiredTests.swift", "status": "removed"},
    {"filename": "Packages/Shared/CmuxFoundation/Tests/CmuxFoundationTests/ClockTests.swift", "status": "modified"},
    {"filename": "Packages/macOS/CmuxNext/Sources/CmuxNextApp/NewTabSparePool.swift", "status": "modified"},
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/NOTES.md", "status": "added"},
    # What the Swift suite runs in steps of its own after the broad pass never goes first: the control target,
    # CloudBringBackTests (a fresh process per case), CommitBoundaryAppKitTests, BranchStateResourcesTests.
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextControlTests/CLISurfaceParityTests.swift", "status": "modified"},
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextControlTests/ControlLaneTests.swift", "status": "added"},
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/CloudBringBackTests.swift", "status": "modified"},
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/CommitBoundaryAppKitTests.swift", "status": "modified"},
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextDaemonTests/BranchStateResourcesTests.swift", "status": "modified"},
    # CmuxNextAppTests' Cloud suites run in a shard of their own (swift-test-shards.py OWN_SHARDS), never beside others.
    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/CloudChatFocusPathsTests.swift", "status": "modified"},
]
FIRST = "InTreePageWindowPlacementTests,NewTabSparePressureTests,PaneCommitMotionTests,RelaunchBeforeHomeEnsuredTests"
RUN_STEP = "Run package tests (changed suites first, then selected targets)"

def retry(files, **kw):
    """A tip whose run gave no verdict (retried), after a red verdict on VERDICT whose diff to the tip is FILES."""
    lost, red_run = tip_run(TIP, age_min=40), tip_run(VERDICT, age_min=200)
    return run([lost, red_run], jobs={lost["id"]: swift_job("failure", "Set up runner"),
                                      red_run["id"]: swift_job("failure", RUN_STEP)},
               files_from={VERDICT: files}, **kw)


def thrown(calls):
    return next(c[1] for c in calls if c[0] == "thrown")


# A retry on the tip: the newest verdict is the red run before it, and its changed suites go first.
p, calls = retry(CHANGED)
check(p["action"] == "dispatch" and p.get("since") == VERDICT, f"a retry must name the newest verdict commit, got {p}")
check(dispatched(calls) == [["dispatch", "cmux-next.yml", "refs/heads/feat-cmux-next",
                             {"tip_swift_suite": "true", "tip_priority_suites": FIRST}]],
      f"the retry must run the suites changed since {VERDICT[:8]} first, got {dispatched(calls)}")
check(["compare", f"{VERDICT}...{TIP}"] in calls, "the changed files come from one compare of the verdict and the tip")
check(any(c[0] == "notice" and "NewTabSparePressureTests" in c[1] for c in calls), "the tick's log names the suites first")

# A new tip the router sends: since is the newest verdict (a red after the last green), not the green.
red_run, green_run = tip_run(VERDICT, age_min=40), tip_run(GREEN, conclusion="success", age_min=90)
p, calls = run([red_run, green_run], jobs={red_run["id"]: swift_job("failure", RUN_STEP)},
               files_from={VERDICT: CHANGED, GREEN: CHANGED + [
                   {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/OldGreenTests.swift", "status": "added"}]},
               reached=True)
check(p["action"] == "route" and p["base"] == GREEN and p.get("since") == VERDICT,
      f"a routed tip must diff the tier from the green and order from the newest verdict, got {p}")
check(priority_inputs(calls) == [FIRST], f"a routed tip's run must take the changed suites first, got {dispatched(calls)}")

# No test file changed since the verdict: no input, the run is the plain tip suite.
p, calls = retry([CHANGED[-3]])
check(dispatched(calls) == [["dispatch", "cmux-next.yml", "refs/heads/feat-cmux-next", {"tip_swift_suite": "true"}]],
      f"with no changed suite the dispatch must send no priority input, got {dispatched(calls)}")
# No earlier verdict at all: nothing to diff from.
p, calls = run([])
check(priority_inputs(calls) == [None] and not any(c[0] == "compare" for c in calls),
      f"with no verdict yet there is nothing to order, got {calls}")
# Past the router's 40 suites its regex stalls swift-testing's filter: none first.
many = [{"filename": f"Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/Wide{i:02d}Tests.swift", "status": "modified"}
        for i in range(41)]
p, calls = retry(many)
check(priority_inputs(calls) == [None], f"41 changed suites must get no first shard, got {priority_inputs(calls)}")
check(any(c[0] == "notice" and "over 40" in c[1] for c in calls), "the notice says why no suite goes first")
p, calls = retry(many[:40])
check(len((priority_inputs(calls)[0] or "").split(",")) == 40, "40 changed suites still go first")

# Before feat-cmux-next's cmux-next.yml takes the input: the suite still runs, without it, and the tick warns.
p, calls = retry(CHANGED, undeclared=["tip_priority_suites"])
check(priority_inputs(calls) == [FIRST, None] and ["sent", True] in calls and ["thrown", None] in calls
      and any(c[0] == "warning" and "tip_priority_suites" in c[1] for c in calls),
      f"a refused priority input must be dropped and the suite dispatched, got {calls}")
# With the priority input sent, any other refusal still fails the tick, after one dispatch call.
NO_REF = "No ref found for: refs/heads/feat-cmux-next"
p, calls = retry(CHANGED, refuse=NO_REF)
check(len(dispatched(calls)) == 1 and thrown(calls) == NO_REF and ["sent", None] in calls,
      f"a refusal other than the undeclared input must fail the tick with one dispatch, got {calls}")
# The newest verdict commit is not an ancestor of the tip (a force push), or GitHub cannot compare: no input, and
# the suite still runs.
p, calls = retry(CHANGED, compare="diverged")
check(priority_inputs(calls) == [None] and ["sent", True] in calls, f"a diverged since must send no input, got {calls}")
p, calls = retry(CHANGED, compare_throws=[VERDICT])
check(priority_inputs(calls) == [None] and ["sent", True] in calls and ["thrown", None] in calls,
      f"a failed compare must send no input and still dispatch, got {calls}")
check(any(c[0] == "notice" and "cannot compare" in c[1] for c in calls), "the notice says the compare failed")
# A red verdict from before the package tests (the build, the layout reducer) tested no suite: it is not the
# since, or the suites changed before it would never go first. The run before it, which ran them, is.
OLDER = "d" * 40
lost, build_red, tests_red = tip_run(TIP, age_min=40), tip_run(VERDICT, age_min=100), tip_run(OLDER, age_min=200)
p, calls = run([lost, build_red, tests_red],
               jobs={lost["id"]: swift_job("failure", "Set up runner"),
                     build_red["id"]: swift_job("failure", "Build package and tests"),
                     tests_red["id"]: swift_job("failure", RUN_STEP)},
               files_from={OLDER: CHANGED, VERDICT: []})
check(p.get("since") == OLDER and priority_inputs(calls) == [FIRST],
      f"a build red must not be the since; the older run that ran its tests is, got {p}, {dispatched(calls)}")
build_red, tests_red = tip_run(VERDICT, age_min=40), tip_run(OLDER, age_min=200)
p, calls = run([build_red, tests_red], jobs={build_red["id"]: swift_job("failure", "Build package and tests"),
                                             tests_red["id"]: swift_job("failure", RUN_STEP)},
               files_from={OLDER: CHANGED, VERDICT: []}, reached=True)
check(p["action"] == "route" and p["base"] == VERDICT and p.get("since") == OLDER,
      f"a routed tip must route from the build red but order from the run that ran its tests, got {p}")
# A long no-verdict streak before the tip: the since search stays inside the read budget and finds nothing.
streak = [tip_run(TIP, age_min=40)] + [tip_run(f"{i:x}".rjust(40, "2"), age_min=60 + 30 * i) for i in range(14)]
p, calls = run(streak, jobs={x["id"]: swift_job("failure", "Set up runner") for x in streak})
check(p["action"] == "dispatch" and not p.get("since") and len([c for c in calls if c[0] == "jobs"]) <= 10,
      f"a no-verdict streak must stay within ten job reads and name no since, got {p}")

# The 422 names only tip_swift_suite (an old cmux-next.yml) while the priority input was sent: not the priority
# input's refusal, so the tick fails after one dispatch call.
p, calls = retry(CHANGED, undeclared=["tip_swift_suite"])
check(len(dispatched(calls)) == 1 and "tip_swift_suite" in (thrown(calls) or ""),
      f"a 422 naming only tip_swift_suite must fail the tick with one dispatch, got {calls}")

# The head moved between the plan and the dispatch (the plan's job reads can wait out rate limits for minutes):
# the run tests the new head, so the suites are listed up to it.
NEWER = "9" * 40
p, calls = retry(CHANGED, heads=[TIP, NEWER])
compares = [c[1] for c in calls if c[0] == "compare"]
check(compares[-1:] == [f"{VERDICT}...{NEWER}"] and priority_inputs(calls) == [FIRST],
      f"the suites must be listed up to the head read at dispatch time, got {compares}")
p, calls = retry(CHANGED, heads=[TIP, "throw"])
compares = [c[1] for c in calls if c[0] == "compare"]
check(compares[-1:] == [f"{VERDICT}...{TIP}"] and priority_inputs(calls) == [FIRST]
      and any(c[0] == "warning" and "head" in c[1] for c in calls),
      f"an unreadable head must fall back to the plan's tip with a warning, got {calls}")

# HQ's dispatcher (fleet-reconciler-tip-suite-dispatch.yml, which starts most Swift suite runs) calls dispatch()
# with no since: it finds the newest finished run that ran its package tests itself.
p, calls = retry(CHANGED, no_since=True)
check(priority_inputs(calls) == [FIRST] and [c[1] for c in calls if c[0] == "compare"][-1:] == [f"{VERDICT}...{TIP}"],
      f"a dispatch with no since must find the newest tested run and order its changed suites, got {calls}")
lost, build_red, tests_red = tip_run(TIP, age_min=40), tip_run(VERDICT, age_min=100), tip_run(OLDER, age_min=200)
going = tip_run("7" * 40, status="in_progress", conclusion=None, age_min=20)
p, calls = run([going, lost, build_red, tests_red],
               jobs={lost["id"]: swift_job("failure", "Set up runner"),
                     build_red["id"]: swift_job("failure", "Build package and tests"),
                     tests_red["id"]: swift_job("failure", RUN_STEP)},
               files_from={OLDER: CHANGED, VERDICT: []}, no_since=True)
check([c[1] for c in calls if c[0] == "compare"][-1:] == [f"{OLDER}...{TIP}"],
      f"with no since, a build red and an in-flight run are passed over for the run that ran its tests, got {calls}")
streak = [tip_run(f"{i:x}".rjust(40, "3"), age_min=30 + 30 * i) for i in range(14)]
p, calls = run(streak, jobs={x["id"]: swift_job("failure", "Set up runner") for x in streak}, no_since=True)
own_reads = [c for c in calls if c[0] == "jobs"]
check(priority_inputs(calls) == [None] and len(own_reads) == 10 and ["sent", True] in calls,
      f"with no since, a no-verdict streak stays within ten job reads and orders nothing, got {own_reads}")

# The daemon suite orders nothing: no compare for it, no input.
p, calls = run([daemon_run(VERDICT)], jobs={}, suite="daemon", files_from={VERDICT: CHANGED}, reached=True)
check(all("tip_priority_suites" not in c[3] for c in dispatched(calls)), f"the daemon suite takes no priority input, got {calls}")
check(not p.get("since"), f"the daemon plan names no since commit, got {p}")

if failures:
    print("FAIL: cmux NEXT tip Swift suite dispatcher\n  " + "\n  ".join(failures))
    sys.exit(1)
print("PASS: cmux NEXT tip Swift suite dispatcher batches the tip suite")
