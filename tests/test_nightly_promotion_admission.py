#!/usr/bin/env python3
"""Behavior of the nightly-next promote guard (scripts/ci/promote-nightly-next.mjs).

The guard runs from main in nightly.yml. Each case drives it against an
in-memory GitHub API (runs, jobs, refs, commits, pull requests, repository
activity, deployment approvals) and checks the decision the workflow acts on:

- G1: a SHA that is not on feat-cmux-next is refused.
- G2 (requireReleaseCompile, off by default since 2026-10-26): only a
  cmux-next.yml push run of this repository proves the Release compile; a
  same-named job in another workflow does not. The lookup retries while
  GitHub's index lags. Off, the promoted commit's own nightly build is the
  compile gate and a tip with no green Release compile is promoted itself.
  The G2 cases set scenario requireReleaseCompile.
- G3 and G4 run only with requireApproval (off by default since 2026-10-27:
  approval is retired); off, they are skipped and read nothing. scenario()
  sets requireApproval so the G3/G4 cases keep testing them.
- G3: a range that changes no release surface file is promoted; a range that
  changes one needs an approval.
- G4: the approval must come from someone who did not land the surface
  change (push actor, PR author or merger, commit author) and did not start
  the run; a missing push actor fails closed.
- G5: the SHA's cmux-tui tree-commit marker (files.cmux.com) reads 200 and
  names it. A 404 refuses with the backfill command; anything else is a
  marker read failure, never "no tree".
- Newest request wins (decideNewest): a newer request GitHub evicted from the
  promote queue in the last day is decided before this request's own commit;
  a person's cancel, an older or ungreen commit and a dry run are not. The
  retired release-surface-ack waiters are never read.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / "scripts" / "ci" / "promote-nightly-next.mjs"
SURFACE = (ROOT / ".github" / "release-surface.txt").read_text(encoding="utf-8")
WORKFLOW = (ROOT / ".github" / "workflows" / "nightly.yml").read_text(encoding="utf-8")

CURRENT = "c" * 40
MID = "d" * 40
SHA = "a" * 40
NEWER = "b" * 40

HARNESS = r"""
// From a file: a long range's scenario is over Linux's 128 KiB limit for one
// environment variable (E2BIG).
const scenario = JSON.parse((await import('node:fs')).readFileSync(process.env.SCENARIO_FILE, 'utf8'));
const guard = await import(process.env.GUARD);
const calls = { dispatchStatuses: [], runs: 0, jobs: 0, activityPages: 0, moves: 0, comparePages: 0, trees: 0, commitReads: 0, commitInFlight: 0, commitMaxInFlight: 0 };
const pullsListCommits = Symbol('listCommits');
const notices = [];
const actions = {
  // Only decideNewest() lists runs without paginating: the promotion requests on main.
  listWorkflowRuns: async (params) => {
    calls.dispatchStatuses.push(params.status);
    if (scenario.dispatchThrows) throw Object.assign(new Error('Service Unavailable'), { status: 503 });
    return { data: { workflow_runs: (scenario.dispatchRuns || []).filter((run) => run.status === params.status) } };
  },
  listJobsForWorkflowRun: Symbol('jobs'),
};
const commits = Object.fromEntries(scenario.commits.map((c) => [c.sha, c]));
const trees = new Map();
function treeOf(sha) {
  if (trees.has(sha)) return trees.get(sha);
  const c = commits[sha];
  if (!c) throw new Error(`no tree for ${sha}`);
  let tree;
  if (c.tree) tree = { ...c.tree };
  else {
    tree = c.parents?.length ? { ...treeOf(c.parents[0].sha) } : {};
    for (const f of c.files || []) tree[f.filename] = sha;
  }
  trees.set(sha, tree);
  return tree;
}
const github = {
  rest: {
    actions,
    // The annotations on a request's promote job (evictedPromotions()).
    checks: { listAnnotations: async ({ check_run_id }) => ({ data: (scenario.annotations || {})[check_run_id] || [] }) },
    git: {
      getRef: async ({ ref }) => {
        if (ref === 'golden/compile' && scenario.goldenRef === 'throw') throw Object.assign(new Error('Bad Gateway'), { status: 502 });
        // G7: by default refs/golden/compile is the requested commit; 'none' is a missing ref.
        if (ref === 'golden/compile' && scenario.goldenRef === 'none') throw Object.assign(new Error('Not Found'), { status: 404 });
        if (ref === 'golden/compile') return { data: { object: { sha: scenario.goldenRef || scenario.sha } } };
        if (ref === 'heads/feat-cmux-next') return { data: { object: { sha: scenario.sourceHead } } };
        if (ref === 'heads/nightly-next') return { data: { object: { sha: scenario.current } } };
        throw Object.assign(new Error('missing'), { status: 404 });
      },
      // Git trees: each commit's tree is its first parent's tree plus its own
      // files (blob = the commit that wrote it), unless the scenario gives an
      // explicit tree (a merge that resolves a conflict).
      // A train commit's message and parents (readTrainCommit()) come from
      // scenario.gitCommits; any other commit has neither, so it is no train.
      getCommit: async ({ commit_sha }) => ({ data: { sha: commit_sha, tree: { sha: `T|${commit_sha}|` }, ...((scenario.gitCommits || {})[commit_sha] || {}) } }),
      getTree: async ({ tree_sha, recursive }) => {
        const [, commitSha, dir] = tree_sha.split('|');
        calls.trees += 1;
        if (scenario.truncatedTree) return { data: { truncated: true, tree: [] } };
        const tree = treeOf(commitSha);
        const prefix = dir ? `${dir}/` : '';
        const entries = [];
        const subdirs = new Set();
        for (const [path, blob] of Object.entries(tree)) {
          if (!path.startsWith(prefix)) continue;
          const rel = path.slice(prefix.length);
          if (recursive || !rel.includes('/')) entries.push({ path: rel, type: 'blob', mode: '100644', sha: blob });
          else subdirs.add(rel.split('/')[0]);
        }
        for (const sub of subdirs) entries.push({ path: sub, type: 'tree', mode: '040000', sha: `T|${commitSha}|${prefix}${sub}` });
        return { data: { truncated: false, tree: entries } };
      },
    },
    repos: {
      // G7: scenario.goldenStatuses is each commit's nightly-golden/compile state.
      listCommitStatusesForRef: async ({ ref }) => ({
        // With no goldenStatuses every commit has a golden pass, so a fallback commit is not refused for want of one.
        data: scenario.goldenStatuses === undefined ? [{ context: 'nightly-golden/compile', state: 'success' }]
          : scenario.goldenStatuses[ref] ? [{ context: 'nightly-golden/compile', state: scenario.goldenStatuses[ref] }] : [],
      }),
      // A small commit graph: compare(base...head) lists every commit reachable
      // from head and not from base (all parents), paginated, with the range's
      // files capped as GitHub caps them.
      compareCommitsWithBasehead: async ({ basehead, per_page = 250, page = 1 }) => {
        const [base, head] = basehead.split('...');
        if ((scenario.compareThrows || []).includes(basehead)) throw Object.assign(new Error('Bad Gateway'), { status: 502 });
        // G1 asks sha...feat-cmux-next; the scenario states that answer.
        if (base === scenario.sha && head === scenario.sourceHead && base !== head) {
          return { data: { status: scenario.onSource[base] || 'diverged' } };
        }
        if (!(head in commits) && head !== scenario.current) throw new Error(`unexpected compare ${basehead}`);
        const reach = (from) => {
          const seen = new Set(); const stack = [from];
          while (stack.length) {
            const c = stack.pop();
            if (!c || seen.has(c)) continue;
            seen.add(c);
            for (const parent of (commits[c]?.parents || [])) stack.push(parent.sha);
          }
          return seen;
        };
        const fromHead = reach(head), fromBase = reach(base);
        const inRange = scenario.commits.filter((c) => fromHead.has(c.sha) && !fromBase.has(c.sha));
        let status = base === head ? 'identical' : fromHead.has(base) ? 'ahead' : fromBase.has(head) ? 'behind' : 'diverged';
        if (base === scenario.current && head === scenario.sha && scenario.rangeStatus) status = scenario.rangeStatus;
        const files = [];
        const names = new Set();
        for (const c of inRange) for (const f of c.files || []) if (!names.has(f.filename)) { names.add(f.filename); files.push(f); }
        const cap = scenario.compareFileCap ?? 300;
        const pageCommits = inRange.slice((page - 1) * per_page, page * per_page).map((c) => ({ sha: c.sha }));
        calls.comparePages += 1;
        return { data: { status, total_commits: scenario.totalCommitsOverride ?? inRange.length, commits: pageCommits, files: files.slice(0, cap) } };
      },
      // Each read takes a little time, as on GitHub, so the test sees how
      // many the guard keeps in flight at once.
      getCommit: async ({ ref, per_page = 300, page = 1 }) => {
        const c = commits[ref];
        if (!c) throw new Error(`unexpected commit ${ref}`);
        calls.commitReads += 1;
        calls.commitInFlight += 1;
        calls.commitMaxInFlight = Math.max(calls.commitMaxInFlight, calls.commitInFlight);
        await new Promise((resolve) => setTimeout(resolve, 1));
        calls.commitInFlight -= 1;
        const all = c.files || [];
        return { data: { ...c, files: all.slice((page - 1) * per_page, page * per_page) } };
      },
    },
    pulls: { get: async ({ pull_number }) => ({ data: scenario.pulls[pull_number] }), listCommits: pullsListCommits },
  },
  paginate: Object.assign(async (method, params) => {
    if (method === pullsListCommits) return scenario.prCommits[params.pull_number] || [];
    if (method === actions.listWorkflowRuns) {
      calls.runs += 1;
      return calls.runs <= scenario.emptyRuns ? [] : scenario.runs;
    }
    if (method === actions.listJobsForWorkflowRun) {
      calls.jobs += 1;
      return scenario.jobs[params.run_id] || [];
    }
    throw new Error('unexpected paginate');
  }, {
    // The activity API pages with a cursor: one event per page here, so the
    // guard must follow the pages instead of re-reading the first one.
    iterator: (route, params) => {
      if (route !== 'GET /repos/{owner}/{repo}/activity' || params.ref !== 'refs/heads/feat-cmux-next') throw new Error(`unexpected iterator ${route}`);
      return (async function* () {
        for (const event of scenario.activity) { calls.activityPages += 1; yield { data: [event] }; }
      })();
    },
  }),
  request: async (route, params) => {
    if (route === 'GET /repos/{owner}/{repo}/commits/{commit_sha}/pulls') {
      // GitHub answers 500 now and then (run 39413299148): the first
      // `pullsErrors` reads of this list fail with a server error.
      calls.pullsReads = (calls.pullsReads || 0) + 1;
      if (calls.pullsReads <= (scenario.pullsErrors || 0)) throw Object.assign(new Error('Server Error'), { status: scenario.pullsErrorStatus || 500 });
      return { data: scenario.commitPulls[params.commit_sha] || [] };
    }
    if (route === 'GET /repos/{owner}/{repo}/actions/workflows/{workflow_id}/runs') {
      calls.pushRead = params;
      if (scenario.pushRun === 'throw') throw Object.assign(new Error('Unavailable'), {status: 503});
      return { data: { workflow_runs: scenario.pushRun ? [scenario.pushRun] : [] } };
    }
    if (route === 'GET /repos/{owner}/{repo}/actions/runs/{run_id}/jobs') {
      calls.resolverRead = params;
      if (scenario.resolver === 'throw') throw new Error('timeout');
      return { data: { jobs: [scenario.resolver] } };
    }
    if (route === 'GET /repos/{owner}/{repo}/actions/runs/{run_id}/approvals') return { data: scenario.approvals };
    if (route === 'GET /repos/{owner}/{repo}/activity' && params.ref === 'refs/heads/nightly-next') {
      calls.targetActivityReads = (calls.targetActivityReads || 0) + 1;
      if (scenario.targetActivity === 'throw') throw Object.assign(new Error('Bad Gateway'), { status: 502 });
      return { data: scenario.targetActivity || [] };
    }
    throw new Error(`unexpected request ${route}`);
  },
};
const core = { notice: (m) => notices.push(m), warning: (m) => notices.push(`warning: ${m}`) };
// G5's tree-commit marker: ready unless scenario.treeMarkers says otherwise
// ({status, body} per commit, or 'throw' for no response).
calls.markerReads = [];
const readTreeMarker = async (sha) => {
  calls.markerReads.push(sha);
  const marker = (scenario.treeMarkers || {})[sha];
  if (marker === 'throw') throw new Error('getaddrinfo ENOTFOUND files.cmux.com');
  return marker || { status: 200, body: { commit: sha, key: 'f'.repeat(40), publishedBy: 'e'.repeat(40), markedBy: 'https://github.com/manaflow-ai/cmux/actions/runs/1' } };
};
// G5's exception: each commit's nightly.yml (scenario.workflows: text per
// commit, or 'throw' for a failed read); an absent entry has no line.
calls.workflowReads = [];
const readWorkflow = async (sha) => {
  calls.workflowReads.push(sha);
  const text = (scenario.workflows || {})[sha];
  if (text === 'throw') throw Object.assign(new Error('Bad Gateway'), { status: 502 });
  return text ?? 'name: Nightly macOS build\n';
};
let newest = null;
const decision = scenario.request !== undefined
  ? (newest = await guard.decideRequest({
      requested: scenario.request, actor: scenario.requestActor,
      ...(scenario.minGapMinutes === undefined ? {} : { minGapMinutes: scenario.minGapMinutes }),
      ...(scenario.nowIso === undefined ? {} : { now: () => Date.parse(scenario.nowIso) }),
      github, core, owner: 'manaflow-ai', repo: 'cmux', runId: 1,
      surfaceText: scenario.surface, sleep: async () => {}, readTreeMarker, readWorkflow,
    })).decision
  : scenario.newest
  ? (newest = await guard.decideNewest({
      github, core, owner: 'manaflow-ai', repo: 'cmux', sha: scenario.sha, runId: 1,
      surfaceText: scenario.surface, sleep: async () => {}, readTreeMarker, readWorkflow,
      ...(scenario.requireReleaseCompile === undefined ? {} : { requireReleaseCompile: scenario.requireReleaseCompile }),
      ...(scenario.requireApproval === undefined ? {} : { requireApproval: scenario.requireApproval }),
    })).decision
  : await guard.decide({
      github, core, owner: 'manaflow-ai', repo: 'cmux', sha: scenario.sha,
      surfaceText: scenario.surface, sleep: async () => {}, readTreeMarker, readWorkflow,
      ...(scenario.requireReleaseCompile === undefined ? {} : { requireReleaseCompile: scenario.requireReleaseCompile }),
      ...(scenario.requireApproval === undefined ? {} : { requireApproval: scenario.requireApproval }),
      // G1' tree check: scenario.trainVerify is its answer, 'throw' a crash.
      verifyTrain: scenario.trainVerify === undefined ? null : async () => {
        if (scenario.trainVerify === 'throw') throw new Error('merge-tree crashed');
        return scenario.trainVerify;
      },
    });
const approvers = await guard.approvedBy({ github, owner: 'manaflow-ai', repo: 'cmux', runId: 1 });
let policy = { require_non_lander_approver: true };
try { policy = guard.parsePolicy(scenario.surface); } catch (error) { /* decide() refused it */ }
const ack = guard.ackDecision({ decision, approvers, triggeringActor: scenario.triggeringActor, expectedCurrent: scenario.current, requireNonLander: policy.require_non_lander_approver });
let moveError = null;
if (scenario.movedTo !== undefined) {
  const moved = { rest: { git: {
    getRef: async () => ({ data: { object: { sha: scenario.movedTo } } }),
    updateRef: async () => { calls.moves += 1; },
    createRef: async () => { calls.moves += 1; },
  } } };
  try { await guard.move({ writer: moved, github: moved, owner: 'manaflow-ai', repo: 'cmux', decision }); }
  catch (error) { moveError = error.message; }
}
console.log(JSON.stringify({ decision, ack, calls, notices, moveError, newest }));
"""


def gate_run(**overrides) -> dict:
    run = {
        "id": 7, "head_sha": SHA, "head_branch": "feat-cmux-next", "event": "push",
        "path": ".github/workflows/cmux-next.yml", "head_repository": {"full_name": "manaflow-ai/cmux"},
    }
    run.update(overrides)
    return run


GREEN = [{"name": "cmux-next Release compile (Xcode 26)", "status": "completed", "conclusion": "success"}]


def scenario(**overrides) -> dict:
    base = {
        "sha": SHA,
        "sourceHead": SHA,
        "current": CURRENT,
        "onSource": {SHA: "identical"},
        "emptyRuns": 0,
        "runs": [gate_run()],
        "jobs": {"7": GREEN},
        "rangeFiles": [{"filename": "Sources/App.swift"}],
        # SHA (Leo's PR merge) -> MID (Lawrence's safe-push) -> CURRENT
        "commits": [
            {"sha": SHA, "parents": [{"sha": MID}], "author": {"login": "teamleaderleo"},
             "committer": {"login": "web-flow"}, "files": [{"filename": "Sources/App.swift"}]},
            {"sha": MID, "parents": [{"sha": CURRENT}], "author": {"login": "lawrencecchen"},
             "committer": {"login": "lawrencecchen"}, "files": [{"filename": "README.md"}]},
            {"sha": CURRENT, "parents": [], "author": {"login": "lawrencecchen"},
             "committer": {"login": "lawrencecchen"}, "files": []},
        ],
        "activity": [
            {"before": MID, "after": SHA, "actor": {"login": "teamleaderleo"}},
            {"before": CURRENT, "after": MID, "actor": {"login": "lawrencecchen"}},
        ],
        "commitPulls": {SHA: [{"number": 5, "merged_at": "2026-10-15T00:00:00Z", "user": {"login": "teamleaderleo"}}]},
        "pulls": {"5": {"merged_by": {"login": "teamleaderleo"}}},
        "prCommits": {},
        "approvals": [],
        "triggeringActor": "github-actions[bot]",
        "surface": SURFACE,
        "requireApproval": True,
    }
    base.update(overrides)
    base["jobs"] = {str(k): v for k, v in base["jobs"].items()}
    base["pulls"] = {str(k): v for k, v in base["pulls"].items()}
    base["prCommits"] = {str(k): v for k, v in base["prCommits"].items()}
    return base


def run(case: dict) -> dict:
    with tempfile.NamedTemporaryFile("w", suffix=".json") as scenario_file:
        json.dump(case, scenario_file)
        scenario_file.flush()
        result = subprocess.run(
            ["node", "--input-type=module", "-e", HARNESS],
            cwd=ROOT,
            env={**os.environ, "SCENARIO_FILE": scenario_file.name, "GUARD": str(GUARD)},
            capture_output=True, text=True, check=False,
        )
    if result.returncode:
        raise RuntimeError(result.stderr)
    return json.loads(result.stdout)


LANDER_RULE_ON = SURFACE.replace("@require_non_lander_approver off", "@require_non_lander_approver on")


def surface_change(lander_rule: bool = True) -> dict:
    case = scenario(rangeFiles=[{"filename": ".github/workflows/nightly.yml"}],
                    surface=LANDER_RULE_ON if lander_rule else SURFACE)
    case["commits"][0]["files"] = [{"filename": ".github/workflows/nightly.yml"}]
    return case


def test_lander_rule_ships_off_and_a_lander_may_approve() -> None:
    assert "@require_non_lander_approver off" in SURFACE
    case = surface_change(lander_rule=False)
    case["approvals"] = [{"state": "approved", "user": {"login": "teamleaderleo"},
                          "environments": [{"name": "release-surface-ack"}]}]
    out = run(case)
    assert out["decision"]["action"] == "needs-ack"
    assert out["ack"]["ok"] and out["ack"]["approver"] == "teamleaderleo", out["ack"]


def test_an_unknown_policy_line_refuses_the_promotion() -> None:
    case = surface_change()
    case["surface"] = SURFACE.replace("@require_non_lander_approver off", "@require_non_lander_approver ON")
    out = run(case)
    assert out["decision"]["action"] == "refuse"
    assert "unknown policy line" in out["decision"]["reason"]


def test_with_the_lander_rule_off_an_unknown_push_actor_does_not_block() -> None:
    case = surface_change(lander_rule=False)
    case["activity"] = []
    case["approvals"] = [{"state": "approved", "user": {"login": "lawrencecchen"},
                          "environments": [{"name": "release-surface-ack"}]}]
    out = run(case)
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert out["ack"]["ok"]


def test_with_the_lander_rule_off_an_approval_is_still_required() -> None:
    out = run(surface_change(lander_rule=False))
    assert not out["ack"]["ok"]


def test_non_surface_range_is_promoted() -> None:
    out = run(scenario())
    assert out["decision"]["action"] == "promote", out
    assert out["ack"]["ok"]


def test_sha_not_on_feat_cmux_next_is_refused() -> None:
    out = run(scenario(onSource={SHA: "diverged"}, sourceHead="e" * 40))
    assert out["decision"]["action"] == "refuse"
    assert "is not on feat-cmux-next" in out["decision"]["reason"]


def test_same_named_job_in_another_workflow_does_not_admit() -> None:
    out = run(scenario(runs=[gate_run(path=".github/workflows/other.yml")], requireReleaseCompile=True))
    assert out["decision"]["action"] == "refuse"
    out = run(scenario(runs=[gate_run(head_repository={"full_name": "someone/cmux"})], requireReleaseCompile=True))
    assert out["decision"]["action"] == "refuse"


def test_tip_without_release_compile_promotes_newest_earlier_green_commit() -> None:
    case = scenario(runs=[gate_run(id=8, head_sha=MID)], jobs={"8": GREEN}, requireReleaseCompile=True)
    out = run(case)
    assert out["decision"]["action"] == "promote", out
    assert out["decision"]["sha"] == MID, out
    assert any("newest green source commit" in note for note in out["notices"]), out["notices"]


def test_fallback_ranks_green_commits_by_ancestry_not_run_time() -> None:
    older, newer, tip = "e" * 40, "d" * 40, "f" * 40
    commits = [
        {"sha": tip, "parents": [{"sha": newer}], "author": {"login": "lawrencecchen"}, "committer": {"login": "lawrencecchen"}, "files": []},
        {"sha": newer, "parents": [{"sha": older}], "author": {"login": "lawrencecchen"}, "committer": {"login": "lawrencecchen"}, "files": []},
        {"sha": older, "parents": [{"sha": CURRENT}], "author": {"login": "lawrencecchen"}, "committer": {"login": "lawrencecchen"}, "files": []},
        {"sha": CURRENT, "parents": [], "author": {"login": "lawrencecchen"}, "committer": {"login": "lawrencecchen"}, "files": []},
    ]
    case = scenario(sha=tip, sourceHead=tip, onSource={tip: "identical"}, commits=commits,
                    runs=[gate_run(id=8, head_sha=older, created_at="2026-10-24T01:00:00Z"), gate_run(id=9, head_sha=newer, created_at="2026-10-24T00:59:00Z")],
                    jobs={"8": GREEN, "9": GREEN}, requireReleaseCompile=True)
    out = run(case)
    assert out["decision"]["action"] == "promote", out
    assert out["decision"]["sha"] == newer, out


def test_fallback_never_promotes_a_descendant_of_an_older_requested_sha() -> None:
    requested, later = "d" * 40, "e" * 40
    commits = [
        {"sha": later, "parents": [{"sha": requested}], "author": {"login": "lawrencecchen"}, "committer": {"login": "lawrencecchen"}, "files": []},
        {"sha": requested, "parents": [{"sha": CURRENT}], "author": {"login": "lawrencecchen"}, "committer": {"login": "lawrencecchen"}, "files": []},
        {"sha": CURRENT, "parents": [], "author": {"login": "lawrencecchen"}, "committer": {"login": "lawrencecchen"}, "files": []},
    ]
    case = scenario(sha=requested, sourceHead=later, onSource={requested: "ahead"}, commits=commits,
                    runs=[gate_run(id=8, head_sha=later)], jobs={"8": GREEN}, requireReleaseCompile=True)
    out = run(case)
    assert out["decision"]["action"] == "refuse", out
    assert "no earlier green source commit" in out["decision"]["reason"], out


def test_a_missing_golden_ref_refuses() -> None:
    out = run(scenario(goldenRef="none"))
    assert out["decision"]["action"] == "refuse" and "does not exist" in out["decision"]["reason"], out


def test_a_golden_commit_is_promoted_itself() -> None:
    out = run(scenario(goldenRef=MID, goldenStatuses={SHA: "success"}))
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out


def test_a_commit_without_a_golden_compile_promotes_the_golden_ref_instead() -> None:
    # 2026-12-06: a manual promote of a commit with no golden status shipped a Release compile break.
    out = run(scenario(goldenRef=MID, goldenStatuses={SHA: "failure"}))
    assert out["decision"]["action"] == "promote", out
    assert out["decision"]["sha"] == MID, out
    assert any("newest commit known to compile" in note for note in out["notices"]), out["notices"]


def test_a_commit_still_compiling_is_promoted_itself_without_waiting() -> None:
    # RFD 0217: its nightly's own Release compile is the compile check; a red one publishes nothing.
    for statuses in ({SHA: "pending"}, {}):
        out = run(scenario(goldenRef=MID, goldenStatuses=statuses))
        assert out["decision"]["action"] == "promote", out
        assert out["decision"]["sha"] == SHA, out
        assert any("without waiting" in note for note in out["notices"]), out["notices"]


def test_an_errored_golden_compile_promotes_the_golden_ref_instead() -> None:
    out = run(scenario(goldenRef=MID, goldenStatuses={SHA: "error"}))
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == MID, out


def test_a_commit_the_golden_ref_is_not_under_is_refused() -> None:
    other = "9" * 40
    case = scenario(goldenRef=other, goldenStatuses={SHA: "failure"})
    case["commits"].append({"sha": other, "parents": [{"sha": CURRENT}], "author": {"login": "x"},
                            "committer": {"login": "x"}, "files": []})
    out = run(case)
    assert out["decision"]["action"] == "refuse", out
    assert "no green nightly-golden/compile" in out["decision"]["reason"], out


def test_an_unreadable_golden_ref_refuses() -> None:
    out = run(scenario(goldenRef="throw"))
    assert out["decision"]["action"] == "refuse" and "cannot be read" in out["decision"]["reason"], out


def test_admission_retries_while_the_index_lags() -> None:
    out = run(scenario(emptyRuns=2, requireReleaseCompile=True))
    assert out["decision"]["action"] == "promote"
    assert out["calls"]["runs"] == 3
    assert any("retry" in notice for notice in out["notices"])


def test_in_progress_success_is_not_admission() -> None:
    out = run(scenario(jobs={7: [dict(GREEN[0], status="in_progress")]}, requireReleaseCompile=True))
    assert out["decision"]["action"] == "refuse"


def test_surface_change_needs_a_non_lander_approval() -> None:
    out = run(surface_change())
    decision = out["decision"]
    assert decision["action"] == "needs-ack", decision
    assert decision["surfaceFiles"] == [".github/workflows/nightly.yml"]
    assert decision["landers"] == ["teamleaderleo"]
    assert not out["ack"]["ok"]  # nobody approved yet


def test_lander_cannot_approve_their_own_surface_change() -> None:
    case = surface_change()
    case["approvals"] = [{"state": "approved", "user": {"login": "teamleaderleo"},
                          "environments": [{"name": "release-surface-ack"}]}]
    assert not run(case)["ack"]["ok"]


def test_other_release_approver_can_approve() -> None:
    case = surface_change()
    case["approvals"] = [{"state": "approved", "user": {"login": "austinywang"},
                          "environments": [{"name": "release-surface-ack"}]}]
    out = run(case)
    assert out["ack"]["ok"], out["ack"]
    assert out["ack"]["approver"] == "austinywang"


def test_approval_for_another_environment_does_not_count() -> None:
    case = surface_change()
    case["approvals"] = [{"state": "approved", "user": {"login": "austinywang"},
                          "environments": [{"name": "release"}]}]
    assert not run(case)["ack"]["ok"]


def test_push_actor_is_a_lander_even_with_a_spoofed_author() -> None:
    case = surface_change()
    # The commit claims Leo as author, but Lawrence's token pushed it.
    case["activity"][0]["actor"] = {"login": "lawrencecchen"}
    case["commitPulls"] = {}
    case["approvals"] = [{"state": "approved", "user": {"login": "lawrencecchen"},
                          "environments": [{"name": "release-surface-ack"}]}]
    out = run(case)
    assert "lawrencecchen" in out["decision"]["landers"]
    assert not out["ack"]["ok"]


def test_unknown_push_actor_fails_closed() -> None:
    case = surface_change()
    case["activity"] = []
    out = run(case)
    assert out["decision"]["action"] == "refuse"
    assert "push actor" in out["decision"]["reason"]


def test_activity_pages_are_followed_and_one_push_covers_its_commits() -> None:
    case = surface_change()
    # One push brought MID and SHA; an unrelated event comes first.
    case["activity"] = [
        {"before": "f" * 40, "after": "e" * 40, "actor": {"login": "austinywang"}},
        {"before": CURRENT, "after": SHA, "actor": {"login": "lawrencecchen"}},
    ]
    out = run(case)
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert "lawrencecchen" in out["decision"]["landers"]
    assert out["calls"]["activityPages"] == 2


def test_a_pr_contributor_is_a_lander() -> None:
    case = surface_change()
    case["prCommits"] = {5: [{"author": {"login": "azooz2003-bit"}, "committer": {"login": "azooz2003-bit"}}]}
    case["approvals"] = [{"state": "approved", "user": {"login": "azooz2003-bit"},
                          "environments": [{"name": "release-surface-ack"}]}]
    out = run(case)
    assert "azooz2003-bit" in out["decision"]["landers"]
    assert not out["ack"]["ok"]


def test_move_refuses_when_nightly_next_moved_after_the_decision() -> None:
    out = run(scenario(movedTo="9" * 40))
    assert out["moveError"] and "request the promotion again" in out["moveError"]
    assert out["calls"]["moves"] == 0
    out = run(scenario(movedTo=CURRENT))
    assert out["moveError"] is None and out["calls"]["moves"] == 1


def test_already_promoted_is_a_quiet_no_op_after_approval() -> None:
    out = run(scenario(current=SHA))
    assert out["decision"]["action"] == "skip"
    assert out["ack"]["ok"] and not out["ack"]["move"]


def commit(sha, parents, files, who="lawrencecchen"):
    return {"sha": sha, "parents": [{"sha": p} for p in parents], "author": {"login": who},
            "committer": {"login": who}, "files": [{"filename": f} for f in files]}


def merge_shaped(touch_surface: bool) -> dict:
    # A lane merged origin/feat-cmux-next (the current nightly-next tip) into
    # its own branch: the tip is the SECOND parent of M, and M's first-parent
    # line never reaches it (run 38871179244 refused this as "cannot walk").
    base0, y, x, m = "0" * 39 + "1", "e" * 40, "f" * 40, "9" * 40
    changed = [".github/workflows/nightly.yml"] if touch_surface else ["Sources/Lane.swift"]
    case = scenario(commits=[
        commit(SHA, [m], ["Sources/App.swift"], "teamleaderleo"),
        commit(m, [x, CURRENT], changed),
        commit(x, [y], changed),
        commit(y, [base0], ["Sources/Old.swift"]),
        commit(CURRENT, [base0], ["Sources/Tip.swift"]),
        commit(base0, [], []),
    ], activity=[{"before": CURRENT, "after": SHA, "actor": {"login": "lawrencecchen"}}],
        commitPulls={}, surface=SURFACE)
    return case


def test_a_tip_on_the_second_parent_of_a_merge_promotes() -> None:
    out = run(merge_shaped(touch_surface=False))
    assert out["decision"]["action"] == "promote", out["decision"]


def test_a_tip_on_the_second_parent_of_a_merge_asks_for_an_ack() -> None:
    out = run(merge_shaped(touch_surface=True))
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert out["decision"]["surfaceFiles"] == [".github/workflows/nightly.yml"]
    assert "lawrencecchen" in out["decision"]["landers"]


def long_range(count, surface_at=None) -> dict:
    shas = [f"{i:040x}" for i in range(1, count + 1)]
    chain = []
    for i, sha in enumerate(shas):
        parent = CURRENT if i == 0 else shas[i - 1]
        files = [".github/workflows/nightly.yml"] if i == surface_at else [f"Sources/F{i}.swift"]
        chain.append(commit(sha, [parent], files))
    chain.reverse()
    head = shas[-1]
    return scenario(sha=head, sourceHead=head, onSource={head: "identical"},
                    runs=[gate_run(head_sha=head)], commits=chain + [commit(CURRENT, [], [])],
                    activity=[{"before": CURRENT, "after": head, "actor": {"login": "teamleaderleo"}}],
                    commitPulls={}, surface=SURFACE)


def test_a_range_over_200_commits_promotes() -> None:
    out = run(long_range(250))
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["calls"]["comparePages"] >= 3  # the commit list was paged


def test_a_range_over_200_commits_with_a_surface_change_asks_for_an_ack() -> None:
    out = run(long_range(250, surface_at=7))
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert out["decision"]["landers"] == ["lawrencecchen", "teamleaderleo"]


def merged_long_range(main_count, side_count, surface_at_side=None) -> dict:
    # A long feat-cmux-next range with a big merge (like the iOS merge
    # ebc7d9c6296): side_count commits on a side branch from CURRENT, merged
    # into a main_count-commit line. Over 1000 commits in all.
    side = [f"a{i:039x}" for i in range(1, side_count + 1)]
    line = [f"b{i:039x}" for i in range(1, main_count + 1)]
    merge = "9" * 39 + "e"
    chain = []
    for i, sha in enumerate(side):
        parent = CURRENT if i == 0 else side[i - 1]
        files = [".github/workflows/nightly.yml"] if i == surface_at_side else [f"ios/S{i}.swift"]
        chain.append(commit(sha, [parent], files, "austinywang"))
    for i, sha in enumerate(line):
        parent = CURRENT if i == 0 else (merge if i == main_count // 2 else line[i - 1])
        chain.append(commit(sha, [parent], [f"Sources/M{i}.swift"]))
    merged = commit(merge, [line[main_count // 2 - 1], side[-1]], [])
    if surface_at_side is not None:
        # The merge keeps the side branch's surface change (the harness tree
        # of a merge is otherwise its first parent's).
        merged["tree"] = {".github/workflows/nightly.yml": side[surface_at_side]}
    chain.append(merged)
    chain.reverse()
    head = line[-1]
    return scenario(sha=head, sourceHead=head, onSource={head: "identical"},
                    runs=[gate_run(head_sha=head)], commits=chain + [commit(CURRENT, [], [])],
                    activity=[{"before": CURRENT, "after": head, "actor": {"login": "teamleaderleo"}}],
                    commitPulls={}, surface=SURFACE)


def test_a_range_over_1000_commits_with_a_merge_promotes() -> None:
    # 304de7d...ad551c0 on 2026-10-20 was 1782 commits, 1549 from one merge:
    # no smaller step existed, so a cap on the range blocked every nightly.
    out = run(merged_long_range(232, 1549))
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["calls"]["comparePages"] >= 18  # every page of the commit list was read


def test_a_surface_change_on_a_late_page_of_a_long_range_still_asks_for_an_ack() -> None:
    # The surface commit sits past the 1000th commit of the list.
    out = run(merged_long_range(232, 1549, surface_at_side=5))
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert out["decision"]["surfaceFiles"] == [".github/workflows/nightly.yml"]
    assert "austinywang" in out["decision"]["landers"], out["decision"]


def test_a_long_surface_range_reads_its_commits_in_parallel_within_a_bound() -> None:
    # Run 39410930509: read one by one, 1782 commits ran the decide job past
    # its 10-minute limit. Reads overlap, but never more than 16 at once.
    out = run(merged_long_range(232, 1549, surface_at_side=5))
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert out["calls"]["commitReads"] >= 1782, out["calls"]
    assert 8 <= out["calls"]["commitMaxInFlight"] <= 16, out["calls"]


def test_a_transient_github_server_error_is_retried() -> None:
    case = scenario(rangeFiles=[{"filename": ".github/workflows/nightly.yml"}], pullsErrors=2)
    case["commits"][0]["files"] = [{"filename": ".github/workflows/nightly.yml"}]
    out = run(case)
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert "teamleaderleo" in out["decision"]["landers"], out["decision"]


def test_a_lasting_github_server_error_still_fails() -> None:
    case = scenario(rangeFiles=[{"filename": ".github/workflows/nightly.yml"}], pullsErrors=99)
    case["commits"][0]["files"] = [{"filename": ".github/workflows/nightly.yml"}]
    try:
        out = run(case)
    except RuntimeError as error:
        assert "Server Error" in str(error), error
    else:
        raise AssertionError(f"a lasting 500 must not decide: {out['decision']}")


def test_a_client_error_is_not_retried() -> None:
    case = scenario(rangeFiles=[{"filename": ".github/workflows/nightly.yml"}], pullsErrors=1, pullsErrorStatus=404)
    case["commits"][0]["files"] = [{"filename": ".github/workflows/nightly.yml"}]
    try:
        out = run(case)
    except RuntimeError as error:
        assert "Server Error" in str(error), error
    else:
        raise AssertionError(f"a 404 must not be retried: {out['decision']}")


def test_a_long_range_the_compare_api_lists_short_is_refused() -> None:
    # total_commits says more than the pages hold: fail closed.
    case = merged_long_range(232, 1549)
    case["totalCommitsOverride"] = 1782 + 40
    out = run(case)
    assert out["decision"]["action"] == "refuse", out["decision"]
    assert "did not list them all" in out["decision"]["reason"]


def test_a_diverged_range_is_refused() -> None:
    out = run(scenario(rangeStatus="diverged"))
    assert out["decision"]["action"] == "refuse", out["decision"]
    assert "is not an ancestor" in out["decision"]["reason"]


def test_a_request_nightly_next_already_contains_is_a_superseded_no_op() -> None:
    # 2026-10-27: requests for 00:30Z landings, dispatched at 04:41Z after a
    # newer commit was promoted, failed with "is not an ancestor". nightly-next
    # already containing the commit is a quiet success that moves nothing.
    out = run(scenario(rangeStatus="behind"))
    assert out["decision"]["action"] == "skip", out["decision"]
    assert "superseded by newer target" in out["decision"]["reason"], out["decision"]
    assert out["ack"]["ok"] and not out["ack"].get("move"), out["ack"]


def test_a_truncated_surface_tree_is_refused() -> None:
    out = run(scenario(truncatedTree=True))
    assert out["decision"]["action"] == "refuse", out["decision"]
    assert "truncated" in out["decision"]["reason"]


def test_a_large_commit_outside_the_surface_still_promotes() -> None:
    big = [f"Sources/G{i}.swift" for i in range(3000)]
    case = scenario(commits=[commit(SHA, [CURRENT], big), commit(CURRENT, [], [])],
                    activity=[{"before": CURRENT, "after": SHA, "actor": {"login": "lawrencecchen"}}],
                    commitPulls={})
    out = run(case)
    assert out["decision"]["action"] == "promote", out["decision"]


def test_a_merge_that_drops_the_old_tips_surface_change_asks_for_an_ack() -> None:
    # The old tip C changed nightly.yml; merge S (first parent M, second parent
    # C) kept M's version. No commit's own diff lists nightly.yml, but the
    # tree from C to the target differs there: it must not promote silently.
    base0, mline, merge = "0" * 39 + "1", "e" * 40, "9" * 40
    nightly = ".github/workflows/nightly.yml"
    case = scenario(commits=[
        commit(SHA, [merge], ["Sources/App.swift"], "teamleaderleo"),
        dict(commit(merge, [mline, CURRENT], []), tree={nightly: base0, "Sources/M.swift": mline}),
        commit(mline, [base0], ["Sources/M.swift"]),
        commit(CURRENT, [base0], [nightly]),
        commit(base0, [], [nightly]),
    ], activity=[{"before": CURRENT, "after": SHA, "actor": {"login": "austinywang"}}], commitPulls={})
    out = run(case)
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert out["decision"]["surfaceFiles"] == [nightly]
    assert "austinywang" in out["decision"]["landers"]


def test_a_merge_that_changes_a_second_surface_file_is_a_lander_too() -> None:
    # Commit A (Leo) touches nightly.yml; merge S (Austin's push) resolves
    # cmux-next.yml to a version no commit's own diff lists.
    base0, a, mline, merge = "0" * 39 + "1", "b" * 40, "e" * 40, "9" * 40
    nightly, gate = ".github/workflows/nightly.yml", ".github/workflows/cmux-next.yml"
    case = scenario(commits=[
        commit(SHA, [merge], ["Sources/App.swift"], "teamleaderleo"),
        dict(commit(merge, [mline, a], []), tree={nightly: a, gate: base0, "Sources/M.swift": mline}),
        commit(a, [CURRENT], [nightly], "teamleaderleo"),
        commit(mline, [base0], ["Sources/M.swift"], "teamleaderleo"),
        commit(CURRENT, [base0], [gate]),
        commit(base0, [], [gate]),
    ], activity=[{"before": CURRENT, "after": SHA, "actor": {"login": "teamleaderleo"}},
                 {"before": "f" * 40, "after": merge, "actor": {"login": "austinywang"}}],
        commitPulls={}, surface=LANDER_RULE_ON)
    out = run(case)
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert out["decision"]["surfaceFiles"] == [gate, nightly]
    assert merge in out["decision"]["touching"], out["decision"]


def test_a_deleted_surface_file_asks_for_an_ack() -> None:
    nightly = ".github/workflows/nightly.yml"
    case = scenario(commits=[
        dict(commit(SHA, [CURRENT], [nightly], "teamleaderleo"), tree={"Sources/App.swift": SHA}),
        commit(CURRENT, [], [nightly, "Sources/App.swift"]),
    ], activity=[{"before": CURRENT, "after": SHA, "actor": {"login": "teamleaderleo"}}], commitPulls={})
    out = run(case)
    assert out["decision"]["action"] == "needs-ack", out["decision"]
    assert out["decision"]["surfaceFiles"] == [nightly]


def test_a_commit_list_the_api_cannot_cover_is_refused() -> None:
    out = run(scenario(totalCommitsOverride=5000))
    assert out["decision"]["action"] == "refuse", out["decision"]


EVICTED = "Canceling since a higher priority waiting request for nightly-next-promote exists"


def with_evicted(evicted_sha: str, *, message: str = EVICTED, age_hours: float = 1, green: bool = True,
                 title: str | None = None) -> dict:
    """SHA is requested after GitHub cancelled run 950's request for evicted_sha in the promote queue."""
    from datetime import datetime, timedelta, timezone

    created = (datetime.now(timezone.utc) - timedelta(hours=age_hours)).strftime("%Y-%m-%dT%H:%M:%SZ")
    case = scenario(newest=True, sourceHead=NEWER, onSource={SHA: "ahead"},
                    runs=[gate_run(), gate_run(id=8, head_sha=NEWER)],
                    jobs={7: GREEN, 8: GREEN if green else [],
                          950: [{"id": 9500, "name": "promote-nightly-next", "status": "completed", "conclusion": "cancelled"}]},
                    dispatchRuns=[{"id": 950, "status": "cancelled", "created_at": created,
                                   "display_title": title or f"Promote nightly-next to {evicted_sha}"}],
                    annotations={"9500": [{"annotation_level": "failure", "message": message}]})
    case["commits"].insert(0, commit(NEWER, [SHA], ["Sources/Newer.swift"]))
    if not green:
        case["requireReleaseCompile"] = True
    return case


def test_a_newer_request_evicted_from_the_queue_is_decided() -> None:
    out = run(with_evicted(NEWER))
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["decision"]["sha"] == NEWER
    assert out["newest"]["requested"] == SHA and not out["newest"]["scanFailed"]
    # One scan, of cancelled requests only: the retired release-surface-ack
    # waiters (waiting, queued or in-progress runs) are never listed.
    assert out["calls"]["dispatchStatuses"] == ["cancelled"], out["calls"]


def test_a_waiting_ack_job_is_not_read() -> None:
    # Run 900 still waits on a release-surface-ack job for NEWER (the
    # 2026-10-16 runs on main that never timed out); nothing reads it.
    case = with_evicted(MID)
    case["jobs"]["900"] = [{"name": f"nightly-next promotion {NEWER} from {CURRENT}", "status": "waiting"}]
    case["dispatchRuns"].append({"id": 900, "status": "waiting"})
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out["decision"]
    assert out["calls"]["dispatchStatuses"] == ["cancelled"], out["calls"]


def two_evicted() -> tuple[dict, str]:
    """Run 950 asked for NEWER and run 951 for SHA2, between SHA and NEWER; both were evicted."""
    sha2 = "e" * 40
    case = with_evicted(NEWER)
    case["commits"][0]["parents"] = [{"sha": sha2}]
    case["commits"].insert(1, commit(sha2, [SHA], ["Sources/Two.swift"]))
    case["runs"].append(gate_run(id=9, head_sha=sha2))
    case["jobs"]["9"] = GREEN
    case["jobs"]["951"] = [{"id": 9510, "name": "promote-nightly-next", "status": "completed", "conclusion": "cancelled"}]
    case["annotations"]["9510"] = [{"annotation_level": "failure", "message": EVICTED}]
    case["dispatchRuns"].append(dict(case["dispatchRuns"][0], id=951, display_title=f"Promote nightly-next to {sha2}"))
    return case, sha2


def test_a_refused_newest_evicted_request_falls_back_to_the_next_newest() -> None:
    # feat-cmux-next is at SHA2 again (NEWER was dropped), so G1 refuses NEWER.
    case, sha2 = two_evicted()
    case["sourceHead"] = sha2
    out = run(case)
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["decision"]["sha"] == sha2
    assert any(notice.startswith(f"{NEWER} is refused") for notice in out["notices"]), out["notices"]


def test_an_evicted_request_that_cannot_be_ordered_is_a_scan_failure() -> None:
    case, sha2 = two_evicted()
    case["compareThrows"] = [f"{NEWER}...{sha2}"]
    out = run(case)
    assert out["newest"]["scanFailed"] is True, out
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out["decision"]


def diverged_evicted() -> dict:
    """NEWER branches off MID, so neither SHA nor NEWER contains the other; feat-cmux-next's tip merges both."""
    tip = "f" * 40
    case = with_evicted(NEWER)
    case["commits"][0]["parents"] = [{"sha": MID}]
    case["commits"].insert(0, commit(tip, [NEWER, SHA], []))
    case["sourceHead"] = tip
    return case


def test_a_diverged_evicted_request_is_decided_when_the_request_is_refused() -> None:
    # nightly-next is not an ancestor of SHA, so SHA is refused; NEWER is promoted.
    case = diverged_evicted()
    case["rangeStatus"] = "diverged"
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == NEWER, out["decision"]
    assert out["newest"]["requested"] == SHA and not out["newest"]["scanFailed"]
    assert any("which diverges from it" in notice for notice in out["notices"]), out["notices"]


def test_a_diverged_evicted_request_waits_while_the_request_is_admitted() -> None:
    out = run(diverged_evicted())
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out["decision"]
    assert out["notices"] == [], out["notices"]


def test_an_uncomparable_evicted_request_is_skipped_not_a_scan_failure() -> None:
    out = run(with_evicted("7" * 40))
    assert not out["newest"]["scanFailed"], out
    assert any("cannot be compared" in notice for notice in out["notices"]), out["notices"]
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA


def test_an_unreadable_eviction_list_decides_the_request_alone() -> None:
    case = with_evicted(NEWER)
    case["dispatchThrows"] = True
    out = run(case)
    assert not out["newest"]["scanFailed"], out
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA
    assert any("cancelled in the promote queue" in notice for notice in out["notices"]), out["notices"]


# The cadence (decideRequest): only the 30-minute tick ("tick:" prefix) or a
# person promotes; a landing's request (github-actions[bot], no prefix) is skipped.
LANDING = "github-actions[bot]"


def test_a_burst_of_landings_promotes_nothing() -> None:
    for sha in (SHA, NEWER, MID):
        out = run(scenario(request=sha, requestActor=LANDING))
        assert out["decision"]["action"] == "skip", out["decision"]
        assert "nightly-next tick" in out["decision"]["reason"], out["decision"]
        # Skipped before any read: no eviction scan, no guard.
        assert out["calls"]["dispatchStatuses"] == [] and out["calls"]["comparePages"] == 0, out["calls"]


def test_the_tick_promotes_through_the_newest_request_guard() -> None:
    out = run(scenario(request=f"tick:{SHA}", requestActor=LANDING))
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out["decision"]
    assert out["newest"]["tick"] and not out["newest"]["dryRun"], out["newest"]
    assert out["calls"]["dispatchStatuses"] == ["cancelled"], out["calls"]


def test_a_tick_with_nothing_new_does_nothing() -> None:
    out = run(scenario(request=f"tick:{CURRENT}", requestActor=LANDING, sha=CURRENT, onSource={CURRENT: "ahead"}))
    assert out["decision"]["action"] == "skip" and "already at" in out["decision"]["reason"], out["decision"]


# The tick gap (tickGapWait): a one-commit tick dispatch skips the rolling rule and its
# own concurrency group, so on 2026-11-30 it moved nightly-next 36 s after the regular
# tick did (db279424 at 13:21:33, 6666eeb9 at 13:22:09). The one writer holds tick
# requests to a gap since nightly-next last moved.
MOVED = [{"timestamp": "2026-11-30T13:21:33Z", "activity_type": "push", "after": CURRENT}]


def test_a_tick_right_behind_a_move_is_skipped() -> None:
    out = run(scenario(request=f"tick:{SHA}", requestActor=LANDING, minGapMinutes=5,
                       nowIso="2026-11-30T13:22:09Z", targetActivity=MOVED))
    assert out["decision"]["action"] == "skip", out["decision"]
    assert "tick gap of 5 min" in out["decision"]["reason"] and "0.6 min ago" in out["decision"]["reason"], out["decision"]
    # Skipped before the eviction scan and the guard.
    assert out["calls"]["dispatchStatuses"] == [] and out["calls"]["comparePages"] == 0, out["calls"]


def test_a_tick_past_the_gap_promotes() -> None:
    out = run(scenario(request=f"tick:{SHA}", requestActor=LANDING, minGapMinutes=5,
                       nowIso="2026-11-30T13:26:34Z", targetActivity=MOVED))
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out["decision"]


def queued_push(**changes):
    # Promotion 49336241748 reached the writer with 49337388434 still waiting
    # for its first resolver. It got a runner at 16:59:11, after the ref moved.
    return scenario(**dict({
        "request": f"tick:{SHA}", "requestActor": LANDING, "minGapMinutes": 5,
        "nowIso": "2026-12-14T16:58:51Z",
        "targetActivity": [{"timestamp": "2026-12-14T16:38:23Z", "after": CURRENT}],
        "pushRun": {"id": 49337388434, "head_sha": CURRENT, "head_branch": "nightly-next",
                    "event": "push", "run_attempt": 1, "status": "in_progress", "created_at": "2026-12-14T16:38:30Z"},
        "resolver": {"name": "resolve-nightly-cmux-tui-client", "status": "queued",
                     "created_at": "2026-12-14T16:39:26Z"},
    }, **changes))


def test_tick_leaves_the_current_queued_resolver_a_bounded_turn() -> None:
    out = run(queued_push())
    assert out["decision"]["action"] == "skip" and "49337388434" in out["decision"]["reason"], out["decision"]
    assert out["calls"]["moves"] == 0
    read = out["calls"]["pushRead"]
    assert (read["workflow_id"], read["branch"], read["event"], read["per_page"]) == ("nightly.yml", "nightly-next", "push", 1)
    assert out["calls"]["resolverRead"]["run_id"] == 49337388434


def test_recovered_tick_also_respects_the_queue_after_candidate_selection() -> None:
    # The real request recovered a newer evicted tick before moving nightly-next.
    case = with_evicted(NEWER, title=f"Promote nightly-next to tick:{NEWER}")
    case["dispatchRuns"][0].update(created_at="2026-12-14T16:44:00Z", triggering_actor={"login": LANDING})
    waiting = queued_push(requestActor="manaflow-glaeda-route[bot]")
    for key in ("nowIso", "targetActivity", "request", "requestActor", "minGapMinutes", "pushRun", "resolver"):
        case[key] = waiting[key]
    out = run(case)
    assert out["decision"]["action"] == "skip" and out["decision"]["sha"] == NEWER, out
    case["resolver"]["status"] = "completed"
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == NEWER, out


def test_queue_hold_needs_current_live_first_attempt_and_positive_evidence() -> None:
    case = queued_push()
    for change in ({"head_sha": NEWER}, {"head_branch": "main"}, {"run_attempt": 2},
                   {"status": "completed"}, {"event": "workflow_dispatch"}, {"created_at": "invalid"}):
        out = run(queued_push(pushRun={**case["pushRun"], **change}))
        assert out["decision"]["action"] == "promote" and "resolverRead" not in out["calls"], out
    for change in ({"name": "nightly webview checks before the signer"}, {"status": "completed"},
                   {"status": "in_progress"}, {"created_at": "2026-12-14T16:57:00Z"}, {"created_at": "invalid"}):
        out = run(queued_push(resolver={**case["resolver"], **change}))
        assert out["decision"]["action"] == "promote", out
    for changes in ({"pushRun": "throw"}, {"resolver": "throw"}, {"pushRun": None}):
        assert run(queued_push(**changes))["decision"]["action"] == "promote"


def test_queue_hold_expires_and_cannot_replace_other_decisions() -> None:
    for changes in ({"nowIso": "2026-12-14T17:08:30Z"}, {"request": SHA, "requestActor": "person"},
                    {"minGapMinutes": 0}, {"requestActor": "person"}):
        out = run(queued_push(**changes))
        assert out["decision"]["action"] == "promote" and "resolverRead" not in out["calls"], out
    refused = run(queued_push(treeMarkers={SHA: {"status": 404}}))
    assert refused["decision"]["action"] == "refuse" and "pushRead" not in refused["calls"], refused


def test_a_persons_dispatch_is_not_held_by_the_tick_gap() -> None:
    out = run(scenario(request=SHA, requestActor="teamleaderleo", minGapMinutes=5,
                       nowIso="2026-11-30T13:22:09Z", targetActivity=MOVED))
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["calls"].get("targetActivityReads", 0) == 0, out["calls"]


def test_an_unreadable_move_time_does_not_hold_the_tick() -> None:
    out = run(scenario(request=f"tick:{SHA}", requestActor=LANDING, minGapMinutes=5,
                       nowIso="2026-11-30T13:22:09Z", targetActivity="throw"))
    assert out["decision"]["action"] == "promote", out["decision"]
    assert any("without the tick gap" in notice for notice in out["notices"]), out["notices"]


def test_the_promote_job_passes_the_tick_gap() -> None:
    assert "TICK_GAP_MINUTES: ${{ vars.NIGHTLY_NEXT_TICK_GAP_MINUTES || '5' }}" in WORKFLOW
    assert "minGapMinutes: Number(process.env.TICK_GAP_MINUTES)," in WORKFLOW


def test_a_persons_dispatch_still_promotes() -> None:
    out = run(scenario(request=SHA, requestActor="teamleaderleo"))
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out["decision"]


def test_a_dry_run_tick_parses_both_prefixes_in_either_order() -> None:
    for request in (f"dry-run:tick:{SHA}", f"tick:dry-run:{SHA}"):
        out = run(scenario(request=request, requestActor=LANDING))
        assert out["newest"]["dryRun"] and out["newest"]["tick"], out["newest"]
        assert out["decision"]["sha"] == SHA, out["decision"]


def test_an_evicted_landing_request_is_not_decided() -> None:
    case = with_evicted(NEWER)
    case["request"], case["requestActor"] = f"tick:{SHA}", LANDING
    case["dispatchRuns"][0]["triggering_actor"] = {"login": LANDING}
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out["decision"]


def test_an_evicted_tick_request_is_decided() -> None:
    case = with_evicted(NEWER, title=f"Promote nightly-next to tick:{NEWER}")
    case["request"], case["requestActor"] = f"tick:{SHA}", LANDING
    case["dispatchRuns"][0]["triggering_actor"] = {"login": LANDING}
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == NEWER, out["decision"]


def test_an_older_evicted_request_does_not_replace_the_request() -> None:
    out = run(with_evicted(MID))
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out["decision"]


def test_an_evicted_request_without_a_green_compile_falls_back_to_the_request() -> None:
    out = run(with_evicted(NEWER, green=False))
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out["decision"]


def test_red_evicted_request_cannot_hide_a_newer_admissible_request() -> None:
    # The newer request's golden fallback may be the current target (skip)
    # or an older unpromoted commit (promote). Neither is the newest viable
    # source when the original request has its own green compile.
    for golden in (CURRENT, MID):
        case = with_evicted(NEWER)
        case.update(requireApproval=False, goldenRef=golden,
                    goldenStatuses={NEWER: "failure", SHA: "success"})
        out = run(case)
        assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out
        assert out["calls"]["markerReads"] == [golden, SHA], out["calls"]


def test_red_evicted_request_checks_the_next_newest_candidate() -> None:
    case, sha2 = two_evicted()
    case.update(requireApproval=False, goldenRef=MID,
                goldenStatuses={NEWER: "failure", sha2: "success", SHA: "success"})
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == sha2, out
    assert out["calls"]["markerReads"] == [MID, sha2], out["calls"]


def test_red_evicted_request_keeps_a_valid_fallback_when_candidates_are_red() -> None:
    case = with_evicted(NEWER)
    case.update(requireApproval=False, goldenRef=MID,
                goldenStatuses={NEWER: "failure", SHA: "failure"})
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == MID, out


def test_red_evicted_request_cannot_bypass_the_original_candidates_marker_gate() -> None:
    case = with_evicted(NEWER)
    case.update(requireApproval=False, goldenRef=MID,
                goldenStatuses={NEWER: "failure", SHA: "success"},
                treeMarkers={SHA: {"status": 200, "body": {"commit": CURRENT}}})
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == MID, out
    assert out["calls"]["markerReads"] == [MID, SHA], out["calls"]


def test_a_green_evicted_request_needs_no_extra_admission() -> None:
    case = with_evicted(NEWER)
    case.update(requireApproval=False, goldenRef=MID,
                goldenStatuses={NEWER: "success", SHA: "success"})
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == NEWER, out
    assert out["calls"]["markerReads"] == [NEWER], out["calls"]


def test_evicted_fallback_at_the_requested_sha_reuses_admission() -> None:
    case = with_evicted(NEWER)
    case.update(requireApproval=False, goldenRef=SHA, goldenStatuses={NEWER: "failure"})
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out
    assert out["calls"]["markerReads"] == [SHA], out["calls"]


def test_a_request_a_person_cancelled_is_not_recovered() -> None:
    out = run(with_evicted(NEWER, message="The run was canceled by @lawrencecchen."))
    assert out["decision"]["sha"] == SHA, out["decision"]


def test_an_evicted_request_older_than_a_day_is_not_recovered() -> None:
    out = run(with_evicted(NEWER, age_hours=25))
    assert out["decision"]["sha"] == SHA, out["decision"]


def test_a_dry_run_request_is_not_recovered() -> None:
    out = run(with_evicted(NEWER, title=f"Promote nightly-next to dry-run:{NEWER}"))
    assert out["decision"]["sha"] == SHA, out["decision"]


def test_the_request_title_names_its_commit() -> None:
    import yaml

    data = yaml.safe_load(WORKFLOW)
    # guard.evictedPromotions() parses this title (REQUEST_TITLE).
    run_name = data["run-name"]
    assert run_name.startswith("${{ inputs.promote_nightly_next_sha && format('Promote nightly-next to {0}', inputs.promote_nightly_next_sha)")
    assert "github.event_name == 'schedule'" in run_name
    assert data["jobs"]["promote-nightly-next"]["permissions"]["checks"] == "read"


def test_workflow_runs_the_guard_from_main_and_gates_the_move() -> None:
    assert "environment: nightly-next-promote" in WORKFLOW
    assert "&& 'release-surface-ack' || ''" in WORKFLOW
    assert "guard.decideRequest({" in WORKFLOW and "TRIGGERING_ACTOR: ${{ github.triggering_actor }}" in WORKFLOW
    assert "ref: ${{ github.sha }}" in WORKFLOW
    assert "if: steps.decide.outputs.action == 'promote' && steps.decide.outputs.dry_run != 'true'" in WORKFLOW
    assert "if: needs.await-release-surface-ack.result == 'success' && needs.promote-nightly-next.outputs.action == 'needs-ack' && needs.promote-nightly-next.outputs.dry_run != 'true'" in WORKFLOW
    assert "group: nightly-next-promote-ack-${{ github.run_id }}" in WORKFLOW
    assert "guard.decideRequest({" in WORKFLOW


def test_non_macos_nightly_next_orchestration_uses_the_trusted_fast_check_fallback() -> None:
    import yaml

    jobs = yaml.safe_load(WORKFLOW)["jobs"]
    for name in (
        "decide",
        "promote-nightly-next",
        "await-release-surface-ack",
        "promote-nightly-next-acked",
        "resolve-nightly-cmux-tui-client",
        "publish-nightly",
        "report-nightly-failure",
    ):
        runner = str(jobs[name]["runs-on"])
        # Owned labels since Blacksmith retired (Leo, 2026-11-29): a key-holding one-job JIT VM (the nightly's own
        # label or the secret one) or the Linux fleet.
        assert ("cmux-need-secret-nightly" in runner or "cmux-need-secret" in runner
                or "cmux-linux" in runner), name
        assert runner != "ubuntu-24.04", name
    probe = yaml.safe_load((ROOT / ".github/workflows/nightly-tag-permission-probe.yml").read_text())
    # The probe holds a write token, so it runs on the secret JIT label.
    assert "cmux-need-secret" in str(probe["jobs"]["probe"]["runs-on"])
    for workflow in ("nightly-next-tick.yml", "nightly-next-feed-watch.yml"):
        document = yaml.safe_load((ROOT / ".github/workflows" / workflow).read_text())
        for name, job in document["jobs"].items():
            runner = str(job.get("runs-on", ""))
            if runner:
                # The owned JIT VM stays the first choice; Blacksmith or Namespace only as overflow (Leo, 2026-12-08:
                # "why cant we just use more blacksmith and namepsace to unstuck these NOW").
                assert ("cmux-need-secret-nightly" in runner or "cmux-need-secret" in runner
                        or "cmux-linux" in runner), f"{workflow}:{name}"


def test_only_the_wait_for_the_approval_is_cancellable() -> None:
    import yaml

    jobs = yaml.safe_load(WORKFLOW)["jobs"]
    wait, move, decide_job = jobs["await-release-surface-ack"], jobs["promote-nightly-next-acked"], jobs["promote-nightly-next"]
    # The waiter: one shared non-cancelling group (a per-run group when the
    # scan failed), the approval environment only for needs-ack, no secrets.
    assert wait["concurrency"]["cancel-in-progress"] is False
    assert wait["concurrency"]["group"].startswith("nightly-next-promote-ack${{")
    assert "scan_failed == 'true' && format('-wait-{0}', github.run_id)" in wait["concurrency"]["group"]
    assert "'release-surface-ack'" in wait["environment"] and "action == 'needs-ack'" in wait["environment"]
    assert wait["permissions"] == {}
    assert "secrets." not in json.dumps(wait)
    # The writers are never in a cancelling group.
    assert move["concurrency"]["cancel-in-progress"] is False and "github.run_id" in move["concurrency"]["group"]
    assert decide_job["concurrency"] == {"group": "nightly-next-promote", "cancel-in-progress": False}
    assert move["needs"] == ["promote-nightly-next", "await-release-surface-ack"]
    assert move["environment"] == "nightly-next-promote"
    assert "requireNonLander: policy.require_non_lander_approver" in WORKFLOW


# ------------------------------------------------------------ train commits (G1'/G2')

TRAIN = "e" * 40
TRAIN_GATE = [{"name": "nightly-next train Release compile", "status": "completed", "conclusion": "success"}]


def train_run(**overrides) -> dict:
    run = {
        "id": 9, "head_sha": TRAIN, "head_branch": "nightly-train/123/1", "event": "workflow_dispatch",
        "path": ".github/workflows/nightly-next-train.yml", "head_repository": {"full_name": "manaflow-ai/cmux"},
    }
    run.update(overrides)
    return run


def train_case(**overrides) -> dict:
    """TRAIN = nightly-next train commit: parents CURRENT (nightly-next) and
    SHA (a feat-cmux-next commit), trailer `Nightly-Train: v1`."""
    case = scenario(sha=TRAIN, runs=[train_run()], jobs={"9": TRAIN_GATE},
                    trainVerify={"ok": True, "reason": "tree is the tip minus 0 revert(s)"})
    case["commits"].insert(0, {"sha": TRAIN, "parents": [{"sha": CURRENT}, {"sha": SHA}],
                               "author": {"login": "github-actions[bot]"}, "committer": {"login": "github-actions[bot]"},
                               "files": []})
    case["gitCommits"] = {TRAIN: {"message": "nightly-next train: x\n\nNightly-Train: v1\n",
                                  "parents": [{"sha": CURRENT}, {"sha": SHA}]}}
    case.update(overrides)
    case["jobs"] = {str(k): v for k, v in case["jobs"].items()}
    return case


def test_a_verified_green_train_commit_promotes() -> None:
    decision = run(train_case())["decision"]
    assert decision["action"] == "promote", decision


def test_a_train_commit_without_a_tree_verifier_is_refused() -> None:
    case = train_case()
    del case["trainVerify"]
    decision = run(case)["decision"]
    assert decision["action"] == "refuse" and "no train tree verifier" in decision["reason"], decision


def test_a_train_commit_whose_tree_is_not_its_reverts_is_refused() -> None:
    decision = run(train_case(trainVerify={"ok": False, "reason": "the tree is not the tip minus its reverts"}))["decision"]
    assert decision["action"] == "refuse" and "minus its reverts" in decision["reason"], decision


def test_a_crashed_tree_check_is_refused() -> None:
    decision = run(train_case(trainVerify="throw"))["decision"]
    assert decision["action"] == "refuse" and "failed to run" in decision["reason"], decision


def test_a_train_commit_needs_its_own_train_gate_run() -> None:
    # The cmux-next.yml push run of its second parent is not the train's gate.
    decision = run(train_case(runs=[gate_run(head_sha=TRAIN)], jobs={"7": GREEN}))["decision"]
    assert decision["action"] == "refuse" and "nightly-next-train.yml" in decision["reason"], decision
    decision = run(train_case(runs=[train_run(head_branch="feat-cmux-next")]))["decision"]
    assert decision["action"] == "refuse", decision
    decision = run(train_case(jobs={"9": [{**TRAIN_GATE[0], "conclusion": "failure"}]}))["decision"]
    assert decision["action"] == "refuse", decision


def test_a_train_commit_on_an_old_nightly_head_is_refused() -> None:
    case = train_case()
    case["gitCommits"][TRAIN]["parents"] = [{"sha": MID}, {"sha": SHA}]
    decision = run(case)["decision"]
    assert decision["action"] == "refuse" and "was made on" in decision["reason"], decision


def test_a_train_commit_a_later_nightly_head_contains_is_a_superseded_no_op() -> None:
    case = train_case()
    case["gitCommits"][TRAIN]["parents"] = [{"sha": MID}, {"sha": SHA}]
    case["rangeStatus"] = "behind"
    decision = run(case)["decision"]
    assert decision["action"] == "skip" and "superseded by newer target" in decision["reason"], decision


def test_a_train_commit_whose_tip_is_not_on_the_source_is_refused() -> None:
    # SHA is not reachable from the feat-cmux-next head MID ("behind").
    decision = run(train_case(sourceHead=MID))["decision"]
    assert decision["action"] == "refuse" and "second parent" in decision["reason"], decision


def test_a_plain_commit_still_takes_g1_and_g2() -> None:
    # No trailer: the train path is not taken even with a verifier present.
    case = scenario(trainVerify={"ok": True, "reason": "unused"})
    assert run(case)["decision"]["action"] == "promote"


def test_the_train_verifier_reads_the_script_verdict() -> None:
    script = r"""
const guard = await import(process.env.GUARD);
const answer = (status, stdout, stderr = '') => () => ({ status, stdout, stderr });
const ok = await guard.trainVerifier('x.py', { spawn: answer(0, 'log\n{"ok": true, "reason": "fine"}\n') })('a'.repeat(40));
const bad = await guard.trainVerifier('x.py', { spawn: answer(1, '{"ok": false, "reason": "differs"}') })('a'.repeat(40));
let crashed = null;
try { await guard.trainVerifier('x.py', { spawn: answer(1, '', 'Traceback') })('a'.repeat(40)); } catch (e) { crashed = e.message; }
console.log(JSON.stringify({ ok, bad, crashed }));
"""
    out = subprocess.run(["node", "--input-type=module", "-e", script], cwd=ROOT, capture_output=True, text=True,
                         env={**os.environ, "GUARD": str(GUARD)}, check=True)
    result = json.loads(out.stdout)
    assert result["ok"] == {"ok": True, "reason": "fine"}
    assert result["bad"] == {"ok": False, "reason": "differs"}
    assert result["crashed"] and "Traceback" in result["crashed"]


def test_both_promote_decisions_pass_the_train_verifier() -> None:
    assert WORKFLOW.count("verifyTrain: guard.trainVerifier(") == 2
    assert WORKFLOW.count("scripts/ci/nightly_next_train.py\n") >= 2


def test_by_default_a_tip_without_a_release_compile_is_promoted_itself() -> None:
    # 2026-10-26: the nightly build compiles the promoted commit and publishes
    # nothing when that fails, so promotion no longer waits for G2.
    case = scenario(runs=[gate_run(id=8, head_sha=MID)], jobs={"8": GREEN})
    out = run(case)
    assert out["decision"]["action"] == "promote", out
    assert out["decision"]["sha"] == SHA, out
    assert out["calls"]["runs"] == 0, out["calls"]
    out = run(scenario(runs=[], jobs={}))
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == SHA, out


def test_by_default_g1_still_refuses_a_commit_off_feat_cmux_next() -> None:
    out = run(scenario(onSource={SHA: "diverged"}, sourceHead="e" * 40, runs=[], jobs={}))
    assert out["decision"]["action"] == "refuse"
    assert "is not on feat-cmux-next" in out["decision"]["reason"]


def test_by_default_a_newer_evicted_request_without_a_compile_is_decided() -> None:
    case = with_evicted(NEWER)
    case["jobs"]["8"] = []
    out = run(case)
    assert out["decision"]["action"] == "promote" and out["decision"]["sha"] == NEWER, out["decision"]


def test_the_workflow_leaves_g2_off() -> None:
    assert "requireReleaseCompile" not in WORKFLOW



def test_by_default_g3_and_g4_are_skipped_and_read_nothing() -> None:
    # Approval is retired, so the release surface (G3) and lander (G4) reads
    # are skipped: no range listing, no tree, no per-commit read.
    case = surface_change(lander_rule=False)
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["decision"]["gates"] == {"G3": "skipped: no approval needed", "G4": "skipped: no approval needed"}
    assert out["decision"]["reason"] == "G3 and G4 skipped: no approval needed"
    assert out["calls"]["trees"] == 0 and out["calls"]["commitReads"] == 0, out["calls"]
    # G1 and the ancestry check (one compare each) still run.
    assert out["calls"]["comparePages"] == 2, out["calls"]
    assert out["ack"]["ok"] and out["ack"]["move"], out["ack"]
    assert "requireApproval" not in WORKFLOW.split("promote-nightly-next-acked:")[0]


def test_g3_and_g4_skip_still_refuses_what_g1_and_ancestry_refuse() -> None:
    case = scenario(onSource={SHA: "diverged"}, sourceHead="e" * 40)
    del case["requireApproval"]
    assert run(case)["decision"]["action"] == "refuse"
    case = scenario(rangeStatus="diverged")
    del case["requireApproval"]
    assert run(case)["decision"]["action"] == "refuse"
    case = scenario(surface=SURFACE.replace("@require_non_lander_approver off", "@require_non_lander_approver ON"))
    del case["requireApproval"]
    assert "unknown policy line" in run(case)["decision"]["reason"]


def test_g4_reads_grow_with_the_range_only_with_require_approval() -> None:
    # A 200-commit range that touches the surface: G4 reads every commit with
    # requireApproval and none without it.
    commits, activity, parent = [], [], CURRENT
    for i in range(200):
        sha = f"{i + 1:040x}"
        commits.append({"sha": sha, "parents": [{"sha": parent}], "author": {"login": "teamleaderleo"},
                        "committer": {"login": "web-flow"}, "files": [{"filename": ".github/workflows/nightly.yml" if i == 0 else "Sources/App.swift"}]})
        activity.append({"before": parent, "after": sha, "actor": {"login": "teamleaderleo"}})
        parent = sha
    commits.reverse()
    activity.reverse()
    commits.append({"sha": CURRENT, "parents": [], "author": {"login": "lawrencecchen"}, "committer": {"login": "lawrencecchen"}, "files": []})
    case = scenario(sha=parent, sourceHead=parent, onSource={parent: "identical"}, commits=commits, activity=activity, commitPulls={})
    approved = run(case)
    assert approved["decision"]["action"] == "needs-ack", approved["decision"]
    assert approved["calls"]["commitReads"] == 200, approved["calls"]
    del case["requireApproval"]
    skipped = run(case)
    assert skipped["decision"]["action"] == "promote", skipped["decision"]
    assert skipped["calls"]["commitReads"] == 0 and skipped["calls"]["trees"] == 0, skipped["calls"]


def test_g5_a_commit_without_a_tree_marker_is_refused_with_the_backfill() -> None:
    # Nightly-next run 40445128409: a promote moved nightly-next to a commit
    # whose cmux-tui tree was still building.
    case = scenario(treeMarkers={SHA: {"status": 404}})
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "refuse", out["decision"]
    reason = out["decision"]["reason"]
    assert "has no cmux-tui tree-commit marker" in reason, reason
    assert "gh workflow run cmux-tui-artifacts.yml -R manaflow-ai/cmux --ref feat-cmux-next" in reason, reason
    assert "nightly-next-tick.yml" in reason, reason
    assert out["calls"]["moves"] == 0


def test_g5_a_marker_read_failure_is_not_a_missing_tree() -> None:
    for marker in ({"status": 503}, {"status": 302}, {"status": 0, "error": "timeout"}, "throw",
                   {"status": 200, "error": "the body does not parse"},
                   {"status": 200, "body": {"commit": NEWER, "key": "f" * 40}},
                   {"status": 200, "body": {"commit": SHA}},
                   {"status": 200, "body": {"commit": SHA, "key": "f" * 40}},
                   {"status": 200, "body": {"commit": SHA, "key": "f" * 40, "publishedBy": "x", "markedBy": "u"}},
                   {"status": 200, "body": {"commit": SHA, "key": "f" * 40, "publishedBy": "e" * 40, "markedBy": ""}}):
        case = scenario(treeMarkers={SHA: marker})
        del case["requireApproval"]
        out = run(case)
        assert out["decision"]["action"] == "refuse", (marker, out["decision"])
        reason = out["decision"]["reason"]
        assert reason.startswith("tree marker read failed"), (marker, reason)
        assert "has no cmux-tui tree-commit marker" not in reason, (marker, reason)


def test_g5_reads_the_marker_of_the_promoted_commit() -> None:
    case = scenario()
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["calls"]["markerReads"] == [SHA], out["calls"]


def test_g5_runs_after_g1() -> None:
    # A commit off feat-cmux-next is refused by G1 before any marker read.
    case = scenario(onSource={SHA: "diverged"}, sourceHead="e" * 40)
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "refuse" and "is not on feat-cmux-next" in out["decision"]["reason"], out["decision"]
    assert out["calls"]["markerReads"] == [], out["calls"]


TREE_AT_INSTALL = "env:\n  NIGHTLY_NEXT_TREE_AT_INSTALL: v1\n"


def test_g5_a_commit_whose_nightly_waits_for_its_tree_is_promoted_without_a_marker() -> None:
    # The landing's build starts while its tree compiles; its nightly.yml
    # waits for the tree at install and gates publication on the marker.
    case = scenario(treeMarkers={SHA: {"status": 404}}, workflows={SHA: TREE_AT_INSTALL})
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["calls"]["workflowReads"] == [SHA], out["calls"]
    assert any("waits for its own tree at install" in n for n in out["notices"]), out["notices"]


def test_g5_the_tree_at_install_exception_needs_the_exact_line() -> None:
    for text in ("name: Nightly macOS build\n",
                 "# NIGHTLY_NEXT_TREE_AT_INSTALL: v1 is not set here\n",
                 "env:\n  NIGHTLY_NEXT_TREE_AT_INSTALL: v2\n"):
        case = scenario(treeMarkers={SHA: {"status": 404}}, workflows={SHA: text})
        del case["requireApproval"]
        out = run(case)
        assert out["decision"]["action"] == "refuse", (text, out["decision"])
        assert "has no cmux-tui tree-commit marker" in out["decision"]["reason"], out["decision"]


def test_g5_an_unreadable_nightly_yml_refuses() -> None:
    case = scenario(treeMarkers={SHA: {"status": 404}}, workflows={SHA: "throw"})
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "refuse", out["decision"]
    reason = out["decision"]["reason"]
    assert "has no cmux-tui tree-commit marker" in reason and "could not be read (502)" in reason, reason


def test_g5_a_marker_read_failure_never_takes_the_tree_at_install_exception() -> None:
    # A malformed marker whose fields carry the 404 reason's words is still a read failure.
    for marker in ({"status": 503}, "throw", {"status": 200, "body": {"commit": SHA}},
                   {"status": 200, "body": {"commit": "has no cmux-tui tree-commit marker"}},
                   {"status": 200, "error": f"{SHA} has no cmux-tui tree-commit marker"}):
        case = scenario(treeMarkers={SHA: marker}, workflows={SHA: TREE_AT_INSTALL})
        del case["requireApproval"]
        out = run(case)
        assert out["decision"]["action"] == "refuse", (marker, out["decision"])
        assert out["decision"]["reason"].startswith("tree marker read failed"), (marker, out["decision"])
        # G6 reads the file once for its size; G5 never consults it for the exception.
        assert out["calls"]["workflowReads"] == [SHA], (marker, out["calls"])


def test_g5_a_published_tree_reads_the_workflow_only_for_g6() -> None:
    case = scenario(workflows={SHA: TREE_AT_INSTALL})
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["calls"]["workflowReads"] == [SHA], out["calls"]


def test_g5_and_g6_share_one_workflow_read() -> None:
    case = scenario(treeMarkers={SHA: {"status": 404}}, workflows={SHA: TREE_AT_INSTALL})
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "promote", out["decision"]
    assert out["calls"]["workflowReads"] == [SHA], out["calls"]


# G6: 2026-11-26, 711b39cb7 and a94af7249 had a 512,450-byte nightly.yml;
# GitHub started no nightly for either and nightly-next published nothing for
# five hours after this guard promoted them.
def test_g6_a_nightly_yml_over_githubs_limit_refuses() -> None:
    case = scenario(workflows={SHA: "#" * 512_449 + "\n"})
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "refuse", out["decision"]
    reason = out["decision"]["reason"]
    assert "512450 bytes" in reason and "512000-byte workflow limit" in reason, reason
    assert out["calls"]["markerReads"] == [], out["calls"]


def test_g6_counts_utf8_bytes_not_characters() -> None:
    # 256,001 two-byte characters: 256,001 characters, 512,002 bytes.
    case = scenario(workflows={SHA: "\u00e9" * 256_001})
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "refuse", out["decision"]
    assert "512002 bytes" in out["decision"]["reason"], out["decision"]


def test_g6_a_nightly_yml_at_the_limit_promotes() -> None:
    case = scenario(workflows={SHA: "#" * 511_999 + "\n"})
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "promote", out["decision"]


def test_g6_an_unreadable_nightly_yml_does_not_block_a_published_tree() -> None:
    case = scenario(workflows={SHA: "throw"})
    del case["requireApproval"]
    out = run(case)
    assert out["decision"]["action"] == "promote", out["decision"]


def test_g5_workflow_reader_reads_the_raw_file_at_the_sha() -> None:
    script = r"""
const guard = await import(process.env.GUARD);
const seen = [];
const github = { rest: { repos: { getContent: async (params) => { seen.push(params); return { data: 'env:\n  NIGHTLY_NEXT_TREE_AT_INSTALL: v1\n' }; } } } };
const yes = await guard.waitsForTreeAtInstall(guard.workflowReader(github, 'manaflow-ai', 'cmux'), 'a'.repeat(40));
const dir = { rest: { repos: { getContent: async () => ({ data: [{ name: 'nightly.yml' }] }) } } };
const notFile = await guard.waitsForTreeAtInstall(guard.workflowReader(dir, 'manaflow-ai', 'cmux'), 'a'.repeat(40));
console.log(JSON.stringify({ seen, yes, notFile }));
"""
    result = subprocess.run(["node", "--input-type=module", "-e", script], cwd=ROOT,
                            env={**os.environ, "GUARD": str(GUARD)}, capture_output=True, text=True, check=True)
    out = json.loads(result.stdout)
    assert out["seen"] == [{"owner": "manaflow-ai", "repo": "cmux", "path": ".github/workflows/nightly.yml",
                            "ref": "a" * 40, "mediaType": {"format": "raw"}}], out
    assert out["yes"] is True, out
    assert "is not a file" in out["notFile"]["error"], out


def test_g5_fetch_reads_the_contract_url_with_a_cache_buster() -> None:
    script = r"""
const guard = await import(process.env.GUARD);
const seen = [];
const ok = await guard.fetchTreeMarker('a'.repeat(40), { now: () => 42, fetchImpl: async (url) => {
  seen.push(url); return { status: 200, json: async () => ({ commit: 'a'.repeat(40), key: 'f'.repeat(40) }) }; } });
const opts = [];
const missing = await guard.fetchTreeMarker('a'.repeat(40), { fetchImpl: async (url, o) => { opts.push(o); return { status: 404, text: async () => 'Not Found' }; } });
const cut = await guard.fetchTreeMarker('a'.repeat(40), { fetchImpl: async () => ({ status: 404, text: async () => { throw new Error('terminated'); } }) });
const moved = await guard.fetchTreeMarker('a'.repeat(40), { fetchImpl: async () => ({ status: 302, json: async () => ({ commit: 'a'.repeat(40) }) }) });
const down = await guard.fetchTreeMarker('a'.repeat(40), { fetchImpl: async () => { throw new Error('ECONNRESET'); } });
const garbled = await guard.fetchTreeMarker('a'.repeat(40), { fetchImpl: async () => ({ status: 200, json: async () => { throw new Error('Unexpected token'); } }) });
console.log(JSON.stringify({ seen, ok, missing, down, garbled, cut, moved, redirect: opts[0].redirect }));
"""
    result = subprocess.run(["node", "--input-type=module", "-e", script], cwd=ROOT,
                            env={**os.environ, "GUARD": str(GUARD)}, capture_output=True, text=True, check=True)
    out = json.loads(result.stdout)
    assert out["seen"] == [f"https://files.cmux.com/cmux-tui/tree-commits/{'a' * 40}.json?t=42"], out
    assert out["ok"]["status"] == 200 and out["ok"]["body"]["commit"] == "a" * 40, out
    assert out["missing"] == {"url": f"https://files.cmux.com/cmux-tui/tree-commits/{'a' * 40}.json", "status": 404}, out
    assert out["down"]["status"] == 0 and "ECONNRESET" in out["down"]["error"], out
    assert out["garbled"]["status"] == 200 and "does not parse" in out["garbled"]["error"], out
    # A 404 cut off mid-body is a read failure, and a redirect is never followed.
    assert out["cut"]["status"] == 0 and "cut off" in out["cut"]["error"], out
    assert out["moved"] == {"url": f"https://files.cmux.com/cmux-tui/tree-commits/{'a' * 40}.json", "status": 302}, out
    assert out["redirect"] == "manual", out


def test_quota_reset_retry_waits_once_without_polling_or_retrying_writes() -> None:
    script = r"""
const guard = await import(process.env.GUARD);
const run = async ({status = 403, remaining = '0', reset = '1100', method = 'GET', alwaysFails = false} = {}) => {
  const waits = [], warnings = [];
  let calls = 0;
  const error = Object.assign(new Error('API rate limit exceeded for installation'), {
    status, response: {headers: {'x-ratelimit-remaining': remaining, 'x-ratelimit-reset': reset}},
  });
  const retry = guard.quotaResetRetry({now: () => 1000000, sleep: async ms => waits.push(ms),
    core: {warning: message => warnings.push(message)}});
  const request = async options => {
    calls++;
    if (calls === 1 || alwaysFails) throw error;
    return {data: options.url};
  };
  let result, failed = false;
  try { result = await retry(request, {method, url: '/repos/manaflow-ai/cmux/git/ref/heads/feat-cmux-next'}); }
  catch (caught) { if (caught !== error) throw caught; failed = true; }
  // The same decision may make many reads: none gets another quota wait.
  try { if (calls === 2) await retry(async () => {throw error}, {method: 'GET'}); }
  catch (caught) { if (caught !== error) throw caught; }
  return {calls, waits, warnings, result, failed};
};
const recovered = await run();
const refused = [];
for (const options of [{status: 401}, {remaining: '1'}, {remaining: undefined, reset: 'bad'},
  {reset: ''}, {reset: 'NaN'}, {reset: 'Infinity'}, {reset: '5000'}, {method: 'POST'}, {method: 'PATCH'}]) {
  refused.push(await run(options));
}
  console.log(JSON.stringify({recovered, refused, exhausted: await run({alwaysFails: true}),
  clockSkew: await run({reset: '999'}), capped: await run({reset: '1300'})}));
"""
    result = subprocess.run(["node", "--input-type=module", "-e", script], cwd=ROOT,
                            env={**os.environ, "GUARD": str(GUARD)}, capture_output=True, text=True, check=True)
    out = json.loads(result.stdout)
    assert out["recovered"]["calls"] == 2 and not out["recovered"]["failed"], out
    assert out["recovered"]["waits"] == [101000], out
    assert len(out["recovered"]["warnings"]) == 1, out
    assert all(case["calls"] == 1 and case["failed"] and not case["waits"] for case in out["refused"]), out
    assert out["exhausted"]["calls"] == 2 and out["exhausted"]["failed"], out
    assert out["exhausted"]["waits"] == [101000], out
    assert out["clockSkew"]["waits"] == [1000], out
    # A reset beyond the three-minute bound returns to the caller without
    # sleeping until the hourly reset; the workflow's read-token fallback
    # keeps the decision on a separate bucket when it is available.
    assert out["capped"]["calls"] == 1 and out["capped"]["failed"] and not out["capped"]["waits"], out


def test_promotion_decision_reads_with_its_own_pool_and_spares() -> None:
    # The full chain is pinned in tests/test_nightly_promote_token_pools.py.
    assert "Mint the release App read token for the decision" in WORKFLOW
    assert "Mint the cmux-bot spare read token" in WORKFLOW
    assert "Mint the quota-isolated read token" in WORKFLOW
    assert ("github-token: ${{ steps.release-read-token.outputs.token || steps.cmux-bot-token.outputs.token"
            " || steps.read-token.outputs.token || github.token }}") in WORKFLOW
    assert "permission-actions: read" in WORKFLOW
    assert "permission-contents: read" in WORKFLOW



def test_workflow_only_classifier_and_tick_gap_bypass() -> None:
    """Workflow/release-tooling-only commits bypass tickGapWait and queuedResolverWait in promote-nightly-next.mjs,
    while app-code and mixed commits remain held by the cadence and resolver guards."""
    script = r"""
const guard = await import(process.env.GUARD);
const CURRENT = '1'.repeat(40);
const WF_SHA = '2'.repeat(40);
const APP_SHA = '3'.repeat(40);
const MIXED_SHA = '4'.repeat(40);
const NOW = Date.parse('2026-12-15T23:30:00Z');
const ONE_MIN_AGO = new Date(NOW - 60_000).toISOString();
const FIFTEEN_MIN_AGO = new Date(NOW - 15 * 60_000).toISOString();

const wfFiles = [
  { filename: '.github/sparse-checkout-default-path.json' },
  { filename: '.github/workflow-job-bounds.json' },
  { filename: '.github/workflows/stable-next.yml' },
  { filename: 'tests/test_ci_gateway_jobs_on_linux.py' },
];
const appFiles = [{ filename: 'Sources/AppDelegate.swift' }];
const mixedFiles = [
  { filename: '.github/workflows/stable-next.yml' },
  { filename: 'Sources/AppDelegate.swift' },
];

const unit = {
  cmux84998: guard.classifyWorkflowOnlyFiles(wfFiles).workflowOnly,
  releaseScript: guard.classifyWorkflowOnlyFiles([{ filename: 'scripts/release/cut-rc.sh' }]).workflowOnly,
  appOnly: guard.classifyWorkflowOnlyFiles(appFiles).workflowOnly,
  mixed: guard.classifyWorkflowOnlyFiles(mixedFiles).workflowOnly,
  renameFromApp: guard.classifyWorkflowOnlyFiles([{ filename: 'scripts/ci/foo.py', previous_filename: 'Sources/Old.swift' }]).workflowOnly,
  empty: guard.classifyWorkflowOnlyFiles([]).workflowOnly,
  truncated: guard.classifyWorkflowOnlyFiles(Array.from({ length: 300 }, (_, i) => ({ filename: `.github/workflows/w${i}.yml` }))).workflowOnly,
  testsOnly: guard.classifyWorkflowOnlyFiles([{ filename: 'tests/test_only.py' }]).workflowOnly,
};

function makeGithub({ filesBySha, lastMoveAt, resolverQueuedAt = null }) {
  return {
    request: async (route, params) => {
      if (route.includes('/activity')) {
        return { data: lastMoveAt ? [{ timestamp: lastMoveAt, after: CURRENT }] : [] };
      }
      if (route.includes('/actions/workflows/{workflow_id}/runs')) {
        if (!resolverQueuedAt) return { data: { workflow_runs: [] } };
        return {
          data: {
            workflow_runs: [{
              id: 777, head_branch: 'nightly-next', head_sha: CURRENT, event: 'push',
              run_attempt: 1, status: 'in_progress', created_at: resolverQueuedAt,
            }],
          },
        };
      }
      if (route.includes('/actions/runs/{run_id}/jobs')) {
        return {
          data: {
            jobs: [{ name: 'resolve-nightly-cmux-tui-client', status: 'queued', created_at: resolverQueuedAt }],
          },
        };
      }
      throw new Error(`unexpected request: ${route}`);
    },
    paginate: async () => [],
    rest: {
      git: {
        getRef: async ({ ref }) => ({ data: { object: { sha: ref === 'heads/nightly-next' ? CURRENT : WF_SHA } } }),
        getCommit: async () => ({ data: { message: 'normal commit', parents: [{ sha: CURRENT }] } }),
      },
      repos: {
        compareCommitsWithBasehead: async ({ basehead }) => {
          const [base, head] = basehead.split('...');
          if (base === CURRENT && filesBySha[head]) {
            return { data: { status: 'ahead', files: filesBySha[head] } };
          }
          return { data: { status: 'identical', files: [] } };
        },
        listCommitStatusesForRef: async () => ({
          data: [{ context: 'nightly-golden/compile', state: 'success', target_url: 'https://github.com/manaflow-ai/cmux/actions/runs/1' }],
        }),
      },
      actions: {
        listWorkflowRuns: async () => ({ data: { workflow_runs: [] } }),
      },
    },
  };
}

const filesBySha = { [WF_SHA]: wfFiles, [APP_SHA]: appFiles, [MIXED_SHA]: mixedFiles };
const core = { notice: () => {}, warning: () => {} };
const common = {
  actor: 'cmux-bot[bot]', owner: 'manaflow-ai', repo: 'cmux', runId: 500,
  surfaceText: '@require_non_lander_approver off\n', minGapMinutes: 5, now: () => NOW, core,
  readTreeMarker: async (sha) => ({ status: 200, body: { commit: sha, key: 'a'.repeat(40), publishedBy: sha, markedBy: 'run-1' } }),
};

// Under active tick gap (last move 1 min ago < 5 min):
// Verified tick:workflow-only: bypasses; spoofed tick:workflow-only: on app or mixed commit fails closed.
const gapGh = makeGithub({ filesBySha, lastMoveAt: ONE_MIN_AGO });
const wfUnderGap = await guard.decideRequest({ ...common, github: gapGh, requested: `tick:workflow-only:${WF_SHA}` });
const appUnderGap = await guard.decideRequest({ ...common, github: gapGh, requested: `tick:workflow-only:${APP_SHA}` });
const mixedUnderGap = await guard.decideRequest({ ...common, github: gapGh, requested: `tick:workflow-only:${MIXED_SHA}` });

// Under queued resolver wait (last move >5 min ago, resolver queued 15 min):
const queueGh = makeGithub({ filesBySha, lastMoveAt: FIFTEEN_MIN_AGO, resolverQueuedAt: FIFTEEN_MIN_AGO });
const wfUnderQueue = await guard.decideRequest({ ...common, github: queueGh, requested: `tick:workflow-only:${WF_SHA}` });
const appUnderQueue = await guard.decideRequest({ ...common, github: queueGh, requested: `tick:workflow-only:${APP_SHA}` });

console.log(JSON.stringify({
  unit,
  wfUnderGap: wfUnderGap.decision.action,
  appUnderGap: { action: appUnderGap.decision.action, reason: appUnderGap.decision.reason },
  mixedUnderGap: { action: mixedUnderGap.decision.action, reason: mixedUnderGap.decision.reason },
  wfUnderQueue: wfUnderQueue.decision.action,
  appUnderQueue: { action: appUnderQueue.decision.action, reason: appUnderQueue.decision.reason },
}));
"""
    result = subprocess.run(
        ["node", "--input-type=module", "-e", script],
        cwd=ROOT, env={**os.environ, "GUARD": str(GUARD)},
        capture_output=True, text=True, check=True,
    )
    out = json.loads(result.stdout)
    assert out["unit"] == {
        "cmux84998": True,
        "releaseScript": True,
        "appOnly": False,
        "mixed": False,
        "renameFromApp": False,
        "empty": False,
        "truncated": False,
        "testsOnly": False,
    }, out["unit"]
    assert out["wfUnderGap"] == "promote", out
    assert out["appUnderGap"]["action"] == "skip" and "tick gap" in out["appUnderGap"]["reason"], out
    assert out["mixedUnderGap"]["action"] == "skip" and "tick gap" in out["mixedUnderGap"]["reason"], out
    assert out["wfUnderQueue"] == "promote", out
    assert out["appUnderQueue"]["action"] == "skip" and "resolver queued" in out["appUnderQueue"]["reason"], out

def main() -> None:
    tests = [value for name, value in globals().items() if name.startswith("test_")]
    for test in tests:
        test()
    print(f"PASS: nightly-next promote guard ({len(tests)} cases)")


if __name__ == "__main__":
    main()
