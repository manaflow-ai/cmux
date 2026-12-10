#!/usr/bin/env python3
"""cmux-next-dev-daily-dispatch.yml hands the publisher the newest finished
cmux NEXT DEV daily run that produced an app.

It used to hand over the newest finished run, failed or not. On 2026-10-14
source run 38584136265 failed (no app) after the older run 38565180800 built
one, so the publisher skipped the failed run ("no successful app-producing
job"). The run with the app was never handed over, and cmux-NEXT-DEV.zip
stayed at 01:59Z.

Runs the workflow's github-script under node with a stubbed GitHub API.
"""
import datetime
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-dev-daily-dispatch.yml"
PUBLISH_WORKFLOW = ROOT / ".github/workflows/cmux-next-dev-daily.yml"
TIP = "f" * 40

failures = []


def check(ok, message):
    if not ok:
        failures.append(message)


text = WORKFLOW.read_text()
schedule = re.findall(r'^    - cron: "([^"]+)"$', text, re.MULTILINE)
check(schedule == ["2-59/5 * * * *"],
      f"the dev dispatcher must run every five minutes, got {schedule}")
# The dispatcher failed when the shared GITHUB_TOKEN budget was spent
# (run 48053007278, 2026-12-08 11:46Z): reads and the publisher dispatch take
# the manaflow-glaeda-route App's budget, and the source dispatch now falls back
# to that App only when GITHUB_TOKEN is rate limited.
check("private-key: ${{ secrets.GLAEDA_ROUTE_APP_KEY }}" in text and "APP_TOKEN: ${{ steps.app-token.outputs.token }}" in text,
      "the dispatcher must read with the manaflow-glaeda-route App token when it can mint one")
check("SPARE_READ_TOKEN: ${{ steps.pool-read.outputs.token }}" in text,
      "the dispatcher must give gh_budget_wait the CI pool token as a read-only spare")
check("spare: process.env.SPARE_READ_TOKEN ? getOctokit(process.env.SPARE_READ_TOKEN) : undefined" in text,
      "the dispatcher must move rate-limited GITHUB_TOKEN reads to the CI pool token")
check("github.rest.git.getRef" not in text and "github.rest.actions.list" not in text,
      "every dispatcher read must go through the App token client")
check("dispatchSource" in text and re.search(r"request\(github\).*DEV source dispatch", text, re.DOTALL) is not None,
      "the DEV build dispatch must start on GITHUB_TOKEN")
check("the dispatcher App takes the source dispatch" in text,
      "a rate-limited GITHUB_TOKEN must fall back to the dispatcher App for the DEV build dispatch")
check("listJobsForWorkflowRun" not in text and "listArtifactsForRepo" in text,
      "the dispatcher must reconcile exact-SHA app artifacts instead of fanning out over source-run jobs")
check(re.search(r"await dispatchSource\(\(client\) => client\.rest\.actions\.createWorkflowDispatch\(\{\s*owner,\s*repo,\s*workflow_id: workflow,", text) is not None,
      "the DEV build dispatch must stay on GITHUB_TOKEN, with the App fallback isolated to rate limits")
check(re.search(r"await call\(\(client\) => client\.rest\.actions\.createWorkflowDispatch\(\{\s*owner,\s*repo,\s*workflow_id: 'cmux-next-dev-daily.yml'", text) is not None,
      "the publisher dispatch must use the App token client")
check("api.rest." not in text,
      "every App-token call must go through call(), which falls back to GITHUB_TOKEN when the App is rate limited")
check("run.head_sha === sha" in text and "activeOrSucceeded" in text,
      "the exact-SHA dedupe guard must remain in the dispatcher")
check("run.conclusion === 'success'" in text and "run.status" in text,
      "a skipped or failed publisher run must not suppress a retry")
publish_text = PUBLISH_WORKFLOW.read_text()
admission = re.search(
    r"id: publication\n.*?^ {10}script: \|\n(.*?)(?=^ {6}- name:)",
    publish_text, re.MULTILINE | re.DOTALL,
)
check(admission is not None, "the publisher must check for a completed publication before building its signer")
if admission:
    receipt_cases = """
const assert = require('node:assert/strict');
const title = 'cmux NEXT DEV daily · publish 42';
const release = {name: 'Publish cmux NEXT DEV', conclusion: 'success'};
const tip = {name: 'Publish the cmux NEXT DEV tip feed', conclusion: 'success'};
const prior = {id: 10, display_title: title, conclusion: 'failure'};
process.env.SOURCE_RUN_ID = '42';

async function decide(runs, receipts) {
  let published = false;
  const context = {repo: {owner: 'manaflow-ai', repo: 'cmux'}, runId: 11};
  const core = {
    notice() {},
    setOutput(key, value) { assert.equal(key, 'published'); published = value === 'true'; },
  };
  const github = {rest: {actions: {
    async listWorkflowRuns(query) {
      assert.equal(query.workflow_id, 'cmux-next-dev-daily.yml');
      assert.equal(query.branch, 'main');
      assert.equal(query.event, 'workflow_dispatch');
      assert.equal(query.status, 'completed');
      return {data: {workflow_runs: runs}};
    },
    async listJobsForWorkflowRun(query) {
      assert.equal(query.filter, 'latest');
      assert.ok(receipts.has(query.run_id), `unexpected jobs request for ${query.run_id}`);
      return {data: {jobs: receipts.get(query.run_id)}};
    },
  }}};
  await (async () => {
ADMISSION
  })();
  return published;
}

(async () => {
  assert.equal(await decide([prior], new Map([[10, [release, tip]]])), true);
  assert.equal(await decide([prior], new Map([[10, [release]]])), false);
  assert.equal(await decide([prior], new Map([[10, [release, {...tip, conclusion: 'failure'}]]])), false);
  assert.equal(await decide([prior, {id: 9, name: title}], new Map([[10, [release]], [9, [tip]]])), false);
  assert.equal(await decide([
    {...prior, id: 11}, {...prior, id: 12, display_title: 'cmux NEXT DEV daily · publish 420'},
    {...prior, id: 13, display_title: 'cmux NEXT DEV candidate · head · source 42'},
  ], new Map()), false);
})().catch(error => { console.error(error); process.exitCode = 1; });
"""
    result = subprocess.run(
        ["node", "-"], input=receipt_cases.replace("ADMISSION", admission.group(1)),
        text=True, capture_output=True, check=False,
    )
    check(result.returncode == 0, f"same-source publication receipt cases failed: {result.stderr}")

# The shared GITHUB_TOKEN budget was spent when the publishers started on
# 2026-10-26 ("Resolve the source run" failed with the installation rate limit).
sign_job = re.search(r"^  sign:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n)", publish_text, re.MULTILINE | re.DOTALL)
sign_text = sign_job.group(1) if sign_job else ""
check("id: read-token" in sign_text and "private-key: ${{ secrets.GLAEDA_ROUTE_APP_KEY }}" in sign_text
      and "permission-actions: read" in sign_text and "permission-actions: write" not in sign_text,
      "the signer must read the source run with the read-only manaflow-glaeda-route token")
# The reads pass github.token and gh_app_token.sh sends each as the App first,
# falling back to github.token on a refusal (runs 41245804266, 41245954158 failed
# when the App's own budget ran out and a bare App token had no fallback).
check("bash .gh-tooling/scripts/ci/gh_app_token.sh --install" in sign_text
      and "GH_APP_TOKEN: ${{ steps.read-token.outputs.token }}" in sign_text
      and "GH_FALLBACK_TOKEN: ${{ github.token }}" in sign_text,
      "every signer source-run read must try the App token, then GITHUB_TOKEN, through gh_app_token.sh")
check("steps.read-token.outputs.token ||" not in sign_text,
      "a signer read that passes the App token itself gets no GITHUB_TOKEN fallback")
check(sign_text.find("gh_app_token.sh --install") < sign_text.find("- name: Resolve the source run"),
      "the gh token wrapper must be installed before the first source-run read")
check("- name: Wait for the API budget before publishing" in publish_text,
      "the release writes must wait for the shared budget instead of failing on it")
for call in ("ghw release upload", "ghw release edit", 'ghw api "repos/$GH_REPO/compare/'):
    check(call in publish_text, f"the release write path must retry through a rate limit: {call}")
check(re.search(r"^\s+gh release (upload|edit) ", publish_text, re.MULTILINE) is None,
      "a release upload or edit must not call gh without the rate-limit retry")
check("ghw release create" not in publish_text,
      "release create makes several requests and must not be replayed")

# ghw itself: a refused attempt's stdout must never reach a capture, and a
# failure that is not the rate limit returns at once.
ghw_src = re.search(r"^          waited_file=.*?^          }$", publish_text, re.MULTILINE | re.DOTALL)
check(bool(ghw_src), "the publish step must define ghw")
if ghw_src and shutil.which("bash"):
    body = "\n".join(line[10:] for line in ghw_src.group(0).splitlines())
    with tempfile.TemporaryDirectory() as tmp:
        stub = Path(tmp) / "gh"
        stub.write_text(
            "#!/bin/bash\n"
            "if [ \"$1\" = api ] && [ \"$2\" = rate_limit ]; then echo $(( $(date +%s) + 1 )); exit 0; fi\n"
            "n=$(cat \"$STUB_DIR/count\" 2>/dev/null || echo 0); echo $((n+1)) > \"$STUB_DIR/count\"\n"
            "if [ \"$n\" -lt 1 ]; then echo '{\"message\":\"API rate limit exceeded\"}'; "
            "echo 'gh: API rate limit exceeded for installation (HTTP 403)' >&2; exit 1; fi\n"
            "if [ \"$1\" = fail ]; then echo other >&2; exit 4; fi\n"
            "echo ahead\n")
        stub.chmod(0o755)
        (Path(tmp) / "fn.sh").write_text(body + "\n")
        script = ('set -euo pipefail; source "$STUB_DIR/fn.sh"; '
                  'status="$(ghw api compare 2>/dev/null)"; printf "%s|" "$status"; '
                  'rm -f "$STUB_DIR/count"; echo 1 > "$STUB_DIR/count"; ghw fail x 2>/dev/null || echo "rc=$?"')
        env = {"PATH": f"{tmp}:/usr/bin:/bin", "STUB_DIR": tmp, "RUNNER_TEMP": tmp}
        result = subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=env, timeout=120)
        check(result.stdout.strip() == "ahead|rc=4",
              f"ghw must print only the successful attempt's stdout and pass other failures through: {result.stdout!r} {result.stderr!r}")
check("workflow_run:" not in publish_text,
      "the publisher must be dispatch-only; unrelated cmux-next completions are not DEV artifacts")
check("SOURCE_RUN_ID: ${{ inputs.source_run_id }}" in publish_text,
      "the publisher must resolve the exact dispatched source run")
check(re.search(r"select\(\.conclusion == \"success\"\) \| \.name' \|\| true", publish_text) is None,
      "a failed source-job read must fail the publisher run, not succeed with nothing published")
check("finishedRuns.slice(0, 10)" not in text,
      "the dispatcher must not hide an older app behind ten failed source runs")
check("appArtifactPrefix = 'cmux-next-dev-daily-unsigned-'" in text and "page <= 5" in text,
      "the dispatcher artifact reconciliation must have a bounded page scan")
# verify is the admission gate since the signer moved to Linux (Apple's codesign runs only
# there): a red verify fails the run on purpose, so the dispatcher hands the source run over
# again instead of counting a build that never published as handled.
verify_job = "\n".join(line for line in publish_text[publish_text.index("\n  verify:\n"):publish_text.index("\n  publish:\n")]
                       .splitlines() if not line.lstrip().startswith("#"))
check("continue-on-error" not in verify_job and "|| true" not in verify_job.split("id: check")[1].split("- name:")[0],
      "verify must not be continue-on-error, and its checks must not be masked")
check("    needs: [sign, runner]\n" in verify_job, "verify runs after sign and its placement job")
check("has no current Release app artifact; retry the handoff" in publish_text,
      "a missing source artifact must fail publication so the dispatcher retries")


# "Resolve the source run" runs while the source run is still in progress:
# cmux-next.yml's request-cmux-next-dev-publish job dispatches this publisher
# from inside the source run, before its trailing jobs (crash ends the app,
# push attribution) finish. On 2026-10-30 every handoff from 17:52Z to 20:23Z
# failed with "is not a finished cmux NEXT DEV daily run" (publisher runs
# 41102066086, 41104689600, 41112384084, 41122647270): each source run's app
# compile had succeeded and its status turned completed 10-90 s later. The
# app-producing job gate (the next step) is what proves the app exists.
def resolve_step_script(text):
    match = re.search(r"^      - name: Resolve the source run\n(?:        .*\n)*?        run: \|\n((?:          .*\n|\n)+)",
                      text, re.MULTILINE)
    return "\n".join(line[10:] for line in match.group(1).splitlines()) if match else ""


resolve_script = resolve_step_script(publish_text)
check(bool(resolve_script), "the publisher must have a Resolve the source run step")
if resolve_script and shutil.which("bash") and shutil.which("jq"):
    source_sha = "0198387c12c98dd2bc224fd2ac0cc51e89ae8177"

    def source_run(status, **overrides):
        run = {"id": 41121021077, "event": "workflow_dispatch", "head_branch": "feat-cmux-next",
               "path": ".github/workflows/cmux-next.yml", "status": status,
               "conclusion": "success" if status == "completed" else None,
               "head_sha": source_sha, "head_repository": {"full_name": "manaflow-ai/cmux"},
               "name": f"cmux NEXT DEV daily · {source_sha}",
               "display_title": f"cmux NEXT DEV daily · {source_sha}"}
        run.update(overrides)
        return run

    def resolve(run):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "run.json").write_text(json.dumps(run))
            stub = Path(tmp) / "gh"
            # gh api PATH --jq FILTER: answer the three reads the step makes.
            stub.write_text(
                "#!/bin/bash\n"
                "path=\"$2\"; filter=\"$4\"\n"
                "case \"$path\" in\n"
                "  */actions/runs/*) jq -r \"$filter\" \"$STUB_DIR/run.json\" ;;\n"
                "  */git/ref/heads/feat-cmux-next) echo " + "e" * 40 + " ;;\n"
                "  */compare/*) echo ahead ;;\n"
                "  *) echo \"unexpected gh $*\" >&2; exit 2 ;;\n"
                "esac\n")
            stub.chmod(0o755)
            env_file = Path(tmp) / "env"
            env = {"PATH": f"{tmp}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "STUB_DIR": tmp,
                   "SOURCE_RUN_ID": str(run["id"]), "GH_REPO": "manaflow-ai/cmux", "GITHUB_ENV": str(env_file)}
            result = subprocess.run(["bash", "-c", resolve_script], capture_output=True, text=True, env=env, timeout=60)
            return result.returncode, env_file.read_text() if env_file.exists() else "", result.stderr

    for status in ("completed", "in_progress"):
        rc, env_out, err = resolve(source_run(status))
        check(rc == 0 and f"SOURCE_SHA={source_sha}" in env_out,
              f"a source run whose status is {status} must resolve (the app gate decides): rc={rc} {err.strip()}")
    for label, run in (("a push run", source_run("in_progress", event="push")),
                       ("another workflow", source_run("in_progress", path=".github/workflows/ci.yml")),
                       ("a fork", source_run("in_progress", head_repository={"full_name": "someone/cmux"})),
                       ("a run named for another SHA", source_run("in_progress", name="cmux NEXT DEV daily · " + "1" * 40,
                                                                 display_title="cmux NEXT DEV daily · " + "1" * 40)),
                       ("a queued run", source_run("queued"))):
        rc, env_out, _ = resolve(run)
        check(rc != 0 and "SOURCE_SHA=" not in env_out, f"{label} must not resolve as a DEV source run")


def script_body():
    text = WORKFLOW.read_text()
    # The dispatch step's script, not the App budget reads around it.
    text = text[text.index("      - name: Dispatch the current feat-cmux-next tip when needed\n"):]
    match = re.search(r"^        with:\n          script: \|\n((?:^            .*\n|^\s*\n)+)", text, re.MULTILINE)
    if not match:
        sys.exit("FAIL: could not find the dispatcher's github-script")
    return "\n".join(line[12:] for line in match.group(1).splitlines())


HARNESS = r"""
const fixture = JSON.parse(require('fs').readFileSync(process.argv[2], 'utf8'));
const calls = [];
const github = { rest: {
  // fixture.tips: successive answers (the tip moving during the tick); the last one repeats.
  git: { getRef: async () => {
    calls.push(['getRef']);
    const sha = fixture.tips ? (fixture.tips.length > 1 ? fixture.tips.shift() : fixture.tips[0]) : fixture.tip;
    return { data: { object: { sha } } };
  } },
  actions: {
    listWorkflowRuns: async ({ workflow_id }) => ({ data: { workflow_runs:
      workflow_id === 'cmux-next.yml' ? fixture.sourceRuns : fixture.publishRuns } }),
    listArtifactsForRepo: async ({ page }) => {
      calls.push(['artifacts', page]);
      const start = (page - 1) * 100;
      return { data: { artifacts: fixture.artifacts.slice(start, start + 100) } };
    },
    createWorkflowDispatch: async (args) => {
      if (!args._app && fixture.sourceDispatch === 'limited' && args.workflow_id === 'cmux-next.yml') {
        const error = new Error('API rate limit exceeded for installation.');
        error.status = 403;
        error.response = { headers: { 'x-ratelimit-remaining': '0' } };
        throw error;
      }
      calls.push(['dispatch', args.workflow_id, args.inputs]);
    },
  },
} };
// fixture.app: 'ok' (an App client that answers like github), 'limited' (every
// call is HTTP 403 with the budget spent) or 'broken' (403 that is no rate limit).
const appClient = { rest: {
  git: { getRef: async (args) => app('getRef', () => github.rest.git.getRef(args)) },
  actions: Object.fromEntries(Object.entries(github.rest.actions).map(([name, fn]) =>
    [name, async (args) => app(name, () => fn(name === 'createWorkflowDispatch' ? {...args, _app: true} : args))])),
} };
async function app(name, answer) {
  calls.push(['app', name]);
  if (fixture.app === 'limited') {
    const error = new Error('API rate limit exceeded for installation.');
    error.status = 403;
    error.response = { headers: { 'x-ratelimit-remaining': '0' } };
    throw error;
  }
  if (fixture.app === 'broken') {
    const error = new Error('Resource not accessible by integration');
    error.status = 403;
    error.response = { headers: { 'x-ratelimit-remaining': '4000' } };
    throw error;
  }
  return answer();
}
const getOctokit = () => appClient;
if (fixture.app) process.env.APP_TOKEN = 'app-token';
const core = { notice: () => {}, warning: () => {}, info: () => {} };
const context = { repo: { owner: 'o', repo: 'r' }, payload: { repository: { default_branch: 'main' } } };
(async () => {
  await (async () => { SCRIPT })();
  console.log(JSON.stringify(calls));
})().catch((e) => { console.error(e); process.exit(1); });
"""


def dev_run(run_id, sha, conclusion):
    return {"id": run_id, "head_sha": sha, "status": "completed", "conclusion": conclusion,
            "name": "cmux-next", "display_title": f"cmux NEXT DEV daily · {sha}"}


def app_job(conclusion):
    return [{"name": "cmux NEXT DEV Release compile", "conclusion": conclusion},
            {"name": "cmux-next path routing", "conclusion": "success"}]


def run(source_runs, jobs, publish_runs=(), app=None, expect_failure=False, tips=None, source_dispatch=None):
    artifacts = []
    source_by_id = {str(run["id"]): run for run in source_runs}
    for run_id, run_jobs in jobs.items():
        if any(job.get("name") == "cmux NEXT DEV Release compile" and job.get("conclusion") == "success"
               for job in run_jobs):
            source = source_by_id.get(str(run_id))
            if source:
                artifacts.append({"name": "cmux-next-dev-daily-unsigned-" + source["head_sha"],
                                  "expired": False, "created_at": "2026-11-24T00:00:00Z",
                                  "workflow_run": {"id": run_id}})
    fixture = {"tip": TIP, "sourceRuns": list(source_runs), "publishRuns": list(publish_runs),
               "jobs": {str(k): v for k, v in jobs.items()}, "artifacts": artifacts, "app": app,
               "sourceDispatch": source_dispatch}
    fixture["tips"] = tips
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "fixture.json").write_text(json.dumps(fixture))
        (Path(tmp) / "run.js").write_text(HARNESS.replace("SCRIPT", script_body()))
        result = subprocess.run(["node", str(Path(tmp) / "run.js"), str(Path(tmp) / "fixture.json")],
                                capture_output=True, text=True)
    if expect_failure:
        return result.returncode != 0
    if result.returncode != 0:
        failures.append(f"the script failed:\n{result.stderr}")
        return []
    return json.loads(result.stdout.strip().splitlines()[-1])


def published(calls):
    return [c[2]["source_run_id"] for c in calls if c[0] == "dispatch" and c[1] == "cmux-next-dev-daily.yml"]


if not shutil.which("node"):
    sys.exit("FAIL: node is required")

# The 2026-10-14 case: the newest finished run failed before its app compile;
# the older one built the app. The older one is published.
calls = run([dev_run(2, "b" * 40, "failure"), dev_run(1, "a" * 40, "success")],
            {2: app_job("skipped"), 1: app_job("success")})
check(published(calls) == ["1"], f"the newest run with an app must be published, got {published(calls)}")

# A run whose app compile passed but whose other checks are red still ships.
calls = run([dev_run(3, "c" * 40, "failure")], {3: app_job("success")})
check(published(calls) == ["3"], f"an unrelated red must not hold back a built app, got {published(calls)}")

# Once the newest app is handed over, an older one is never published after it.
calls = run([dev_run(5, "e" * 40, "success"), dev_run(4, "d" * 40, "success")],
            {5: app_job("success"), 4: app_job("success")},
            [{"name": "x", "display_title": "cmux NEXT DEV daily · publish 5", "status": "completed", "conclusion": "success"}])
check(published(calls) == [], f"a handled newest app must stop the search, got {published(calls)}")

# A skipped publisher workflow_run is not a handoff receipt. Retry publication
# rather than treating the skipped run as already handled.
calls = run([dev_run(8, "8" * 40, "success")], {8: app_job("success")},
            [{"name": "x", "display_title": "cmux NEXT DEV daily · publish 8",
              "status": "completed", "conclusion": "skipped"}])
check(published(calls) == ["8"], f"a skipped publisher must be retried, got {published(calls)}")

# One DEV build in flight (2026-11-28: the old five-minute rule let up to four 20-minute Release
# builds run side by side, about 22 runner-minutes per merged PR): a push kick for a newer tip
# waits for the next push or tick after the running build instead of starting another.
def built(calls):
    return [c[2]["dev_daily_sha"] for c in calls if c[0] == "dispatch" and c[1] == "cmux-next.yml"]


def active_run(run_id, sha, age_s, status="in_progress", title=None, name="cmux-next"):
    created = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(seconds=age_s)
    return {"id": run_id, "head_sha": sha, "status": status, "conclusion": None,
            "created_at": created.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "name": name, "display_title": title or f"cmux NEXT DEV daily · {sha}"}


for status in ("queued", "requested", "waiting", "pending", "in_progress"):
    calls = run([active_run(20, "2" * 40, 60, status=status)], {})
    check(built(calls) == [], f"a {status} DEV build must space the next one, got {built(calls)}")
calls = run([active_run(20, "2" * 40, 60, title="cmux-next", name=f"cmux NEXT DEV daily · {'2' * 40}")], {})
check(built(calls) == [], f"a DEV build named by run.name must space the next one, got {built(calls)}")
for title in ("cmux NEXT DEV daily · publish 123", "cmux NEXT DEV daily · abc", f"cmux NEXT DEV daily · {'2' * 40} extra"):
    calls = run([active_run(20, "2" * 40, 60, title=title)], {})
    check(built(calls) == [TIP], f"{title!r} is not a dispatched DEV build and must not space the tip, got {built(calls)}")
calls = run([active_run(21, "2" * 40, 25 * 60)], {})
check(built(calls) == [], f"a DEV build still running after 25 minutes must hold the tip, got {built(calls)}")
calls = run([active_run(21, "2" * 40, 4 * 60 * 60)], {})
check(built(calls) == [TIP], f"a DEV build in flight past 3 hours is stuck and must not hold the tip, got {built(calls)}")


def done_run(run_id, sha, age_s, conclusion="success", head=None):
    r = active_run(run_id, head or sha, age_s, status="completed", title=f"cmux NEXT DEV daily · {sha}")
    r["conclusion"] = conclusion
    return r


# At most one new DEV build per interval (vars.CI_DEV_BUILD_MIN_INTERVAL_MIN, default 30 minutes).
calls = run([done_run(23, "2" * 40, 10 * 60)], {23: app_job("success")})
check(built(calls) == [], f"a DEV build that succeeded 10 minutes ago must space the next one, got {built(calls)}")
calls = run([done_run(24, "2" * 40, 31 * 60)], {24: app_job("success")})
check(built(calls) == [TIP], f"a DEV build that succeeded over 30 minutes ago must not hold the tip, got {built(calls)}")
calls = run([done_run(25, "2" * 40, 10 * 60, head="3" * 40)], {25: app_job("skipped")})
check(built(calls) == [TIP], f"a green superseded DEV run (built nothing) must not space the tip, got {built(calls)}")
calls = run([done_run(26, "2" * 40, 10 * 60, conclusion="failure")], {26: app_job("failure")})
check(built(calls) == [TIP], f"a red DEV run must not space the tip, got {built(calls)}")
wf_text = WORKFLOW.read_text()
check("DEV_BUILD_MIN_INTERVAL_MIN: ${{ vars.CI_DEV_BUILD_MIN_INTERVAL_MIN || '30' }}" in wf_text,
      "the interval must come from vars.CI_DEV_BUILD_MIN_INTERVAL_MIN, default 30 minutes")
finished = dev_run(22, "2" * 40, "failure")
finished["created_at"] = active_run(22, "2" * 40, 60)["created_at"]
calls = run([finished], {22: app_job("failure")})
check(built(calls) == [TIP], f"a finished DEV build must not space the next one, got {built(calls)}")
check(run([], {}) and built(run([], {})) == [TIP], "with no DEV build running the tip is built")

# 2026-11-27: the reads before the dispatch took about 20 s (tick 45958399125), a
# merge landed meanwhile, and the run was superseded (dev_daily_sha != github.sha)
# and built nothing; about half that day's DEV runs were. The tip is read again
# right before the dispatch, and the run asks for the new one.
moved = "4" * 40
calls = run([], {}, tips=[TIP, moved])
check(built(calls) == [moved], f"a tip that moved during the tick must be the one asked for, got {built(calls)}")
check([c for c in calls if c[0] in ("getRef", "dispatch")][-2][0] == "getRef",
      f"the last read before the dispatch must be the tip, got {calls}")
calls = run([], {}, tips=[TIP, TIP])
check(built(calls) == [TIP], f"an unmoved tip is asked for as before, got {built(calls)}")

# The App token reads and hands over the publisher when its budget lasts.
calls = run([dev_run(9, "9" * 40, "success")], {9: app_job("success")}, app="ok")
check(published(calls) == ["9"] and ["app", "getRef"] in calls,
      f"with a working App token the dispatcher must read through it, got {calls}")

# 2026-11-01: the App's 5000/h was spent and every tick failed on its first read
# while GITHUB_TOKEN sat unused. The tick now moves to GITHUB_TOKEN and still
# publishes the built app and asks for the tip.
calls = run([dev_run(10, "a" * 40, "success")], {10: app_job("success")}, app="limited")
check(published(calls) == ["10"] and built(calls) == [TIP],
      f"a rate-limited App token must fall back to GITHUB_TOKEN, got {calls}")
check([c for c in calls if c[0] == "app"] == [["app", "getRef"]],
      f"after one rate-limited call the rest of the tick must skip the App token, got {calls}")

# The scheduled tick's shared installation token can be spent after its reads
# succeed. The source dispatch must then use the still-available dispatcher App
# token, keeping the DEV build request alive for this tip.
calls = run([], {}, app="ok", source_dispatch="limited")
check(built(calls) == [TIP],
      f"a rate-limited source dispatch must fall back to the dispatcher App, got {calls}")

# A 403 that is not a rate limit (a permission problem) still fails the tick.
check(run([], {}, app="broken", expect_failure=True) is True,
      "a non-rate-limit App error must fail the dispatcher, not fall back silently")

# The newest finished source run's publish run was cancelled by a newer publish
# run's supersede job (scripts/ci/cmux_next_dev_publish_supersede.py): that newer
# run's source (cmux-next.yml hands it over from inside the run, before the run
# finishes) is in flight or published. Publish and the tip feed never roll back,
# so handing the older source over again would only queue a run that can never
# publish, holding a Mac slot (2026-11-09: seven open publish runs).
def publish_run(source, status, conclusion=None):
    return {"name": "x", "display_title": f"cmux NEXT DEV daily · publish {source}",
            "status": status, "conclusion": conclusion}


for status, conclusion in (("in_progress", None), ("queued", None), ("completed", "success")):
    calls = run([dev_run(12, "c" * 40, "success")], {12: app_job("success")},
                [publish_run(12, "completed", "cancelled"), publish_run(13, status, conclusion)])
    check(published(calls) == [],
          f"a newer {status} {conclusion or ''} publish run must stop the older source's handoff, got {published(calls)}")
# A newer publish run that failed or was cancelled supersedes nothing: the built app is handed over again.
for conclusion in ("failure", "cancelled"):
    calls = run([dev_run(12, "c" * 40, "success")], {12: app_job("success")},
                [publish_run(12, "completed", "cancelled"), publish_run(13, "completed", conclusion)])
    check(published(calls) == ["12"], f"a {conclusion} newer publish run must not stop the handoff, got {published(calls)}")
# An older source's publish run in flight never stops a newer source's handoff.
calls = run([dev_run(12, "c" * 40, "success")], {12: app_job("success")}, [publish_run(11, "in_progress")])
check(published(calls) == ["12"], f"an older publish run must not stop a newer handoff, got {published(calls)}")

# No finished run has an app: nothing is published.
calls = run([dev_run(7, "7" * 40, "failure"), dev_run(6, "6" * 40, "failure")],
            {7: app_job("failure"), 6: app_job("skipped")})
check(published(calls) == [], f"runs without an app must not be published, got {published(calls)}")

if failures:
    print("FAIL: cmux NEXT DEV daily dispatcher\n  " + "\n  ".join(failures))
    sys.exit(1)
print("PASS: cmux NEXT DEV daily dispatcher hands over the newest run with an app")
