// The plan of .github/workflows/cmux-next-tip-swift-suite-dispatch.yml: whether this tick asks
// cmux-next.yml for a tip suite run on the feat-cmux-next tip, for each suite in SUITES.
//
// A feat-cmux-next push skips swift-test and daemon-test, so the tip suites are how a Swift or
// live-daemon test red on the base shows: their "cmux-next swift test" and "cmux-next daemon tests"
// jobs run on the tip, and scripts/ci/base_red_excuse.py reads them (it looks the runs up by name
// when base pushes crowd them out of its window). Per suite, one run at a time, at most one per
// 30-minute tick, and only when its tier changed:
//   - skip while a tip suite run is in flight, or when one was created in the last MIN_GAP_MS
//     (25 min, not 30: a late cron tick must not push the next run back a whole tick). A run in
//     flight for STALE_INFLIGHT_MS whose suite job never started (still queued, no runner took it,
//     or not created at all) is stale, not in flight: it is named in the reason and the tick goes
//     on (run 45040477313 sat queued for hours and held every tick until it was cancelled by hand);
//   - the tip already has a verdict for the suite's job (pass or fail): skip;
//   - the tip has runs but no verdict (the runner was lost, "Set up runner" failed, the run was
//     cancelled, no test step ran): retry, at most MAX_ATTEMPTS runs per tip in all;
//   - a new tip: find the last green (the newest tip suite run whose job passed; with none
//     within MAX_JOB_READS job reads, the newest red). None, or not an ancestor of the tip:
//     dispatch. A suite with everyLandings dispatches once the tip is that many commits past it,
//     so the base keeps a fresh verdict whatever changed. Else "route": the workflow diffs
//     green..tip and asks cmux-next's own router (scripts/ci/cmux_next_route.py on the tip)
//     whether that diff reaches the suite's tier, and dispatches only then.
// A verdict is read from the suite's job, never from the run's overall conclusion.
//
// The Swift suite runs first the suites whose test files changed since the newest tip suite run that ran
// its package tests (cmux-next.yml's tip_priority_suites input, its SWIFT_PRIORITY_FILTER): the broad pass
// runs largest shards first and spills what its deadline leaves, so on 2026-12-02 three suites merged that
// morning had run nowhere by evening (four tip runs red or cancelled, the later shards never reached).
// HQ's fleet-reconciler-tip-suite-dispatch.yml starts most Swift suite runs with its own plan; it calls this
// file's dispatch() without a `since`, which then finds it (prioritySince()).
//
// A run is a tip suite run by its name, `<title><tested sha>`. The daemon suite's tree may still be
// publishing when it starts; its same-tree run then tests the recorded sha after the tip has moved
// (cmux_next_tree_notify.py), so the tested commit is read from the name, not the run's head_sha.
'use strict';

const SOURCE = 'feat-cmux-next';
const WORKFLOW = 'cmux-next.yml';
const SUITES = {
  swift: { title: 'cmux-next tip Swift suite · ', job: 'cmux-next swift test', input: 'tip_swift_suite',
           priorityInput: 'tip_priority_suites' },
  // Most landings reach the daemon tier, but a burst that does not still leaves base_red_excuse.py a
  // fresh base verdict to compare with every 20 landings.
  daemon: { title: 'cmux-next tip daemon suite · ', job: 'cmux-next daemon tests', input: 'tip_daemon_suite',
            everyLandings: 20, deferrable: true },
};
// Steps whose failure is a verdict on the code: the package build and the test steps.
const VERDICT_STEP = /^(Build package and tests|Run |Test |Script tests)/;
// The Swift suite's step that runs the changed suites first, then the broad pass. A red verdict from an earlier
// step (the build, the layout reducer's cargo test) skips it: that run tested no suite.
const PACKAGE_TESTS_STEP = /^Run package tests\b/;
const MIN_GAP_MS = 25 * 60 * 1000;
const MAX_ATTEMPTS = 3;
// An in-flight run this old whose suite job no runner has taken no longer holds the tick.
const STALE_INFLIGHT_MS = 2 * 60 * 60 * 1000;
// Job listings per tick, so a long red streak cannot spend the token's budget.
const MAX_JOB_READS = 10;
// A daemon suite run whose tree was still publishing ends with daemon-test skipped and leaves a tree
// wait marker; the publish then starts its same-tree run (named like it, so it reads as in flight).
// Until then the run is pending, not a no-verdict run to retry: a retry would start a second same-tree
// run of the same sha. A tree publishes within the hour; after DEFERRED_GRACE_MS it is a lost run.
const DEFERRED_GRACE_MS = 90 * 60 * 1000;
const SWIFT_JOB = SUITES.swift.job;
const SHA = /^[0-9a-f]{40}$/;
// A changed CmuxNext test file and the suite it holds: `FooTests.swift` and its extension files
// `FooTests+Part.swift` hold FooTests (group 2); group 1 is the test target. A changed source file names no suite
// here: its own suites already ran on the change's pull request or come in the broad pass.
const TEST_FILE = /^Packages\/macOS\/CmuxNext\/Tests\/([^/]+)\/(?:[^/]+\/)*([A-Za-z_][A-Za-z0-9_]*Tests)(?:\+[^/]*)?\.swift$/;
// What the Swift suite runs in steps of its own after the broad pass, never in one process with other suites
// (feat-cmux-next's swift-test-package-tests.sh: --exclude CmuxNextControlTests, --skip of the rest): never first.
// CloudBringBackTests runs each case in a fresh process, CommitBoundaryAppKitTests reads every main run loop
// observer, and the control target has its own step.
const OWN_STEP_TARGETS = new Set(['CmuxNextControlTests']);
const OWN_STEP_SUITES = new Set(['BranchStateResourcesTests', 'CLISurfaceParityTests', 'CloudBringBackTests',
  'CommitBoundaryAppKitTests']);
// Suite families the broad pass runs in a shard of their own, never beside other suites (feat-cmux-next's
// swift-test-shards.py OWN_SHARDS: the Cloud suites drive brokers and daemons under 30-60 s deadlines): never first.
const OWN_SHARD_FAMILIES = [['CmuxNextAppTests', 'Cloud']];
// GitHub lists at most this many files of a comparison; a longer diff may leave a changed suite out (it
// still runs in the broad pass, as before).
const COMPARE_FILES_CAP = 300;
// More changed suites than this get no first shard: the router's MAX_PRIORITY_SUITES, whose regex past it
// stalled swift-testing's filter before any test ran (cmux#27236).
const MAX_PRIORITY_SUITES = 40;

function suiteOf(name) {
  const suite = SUITES[name || 'swift'];
  if (!suite) throw new Error(`unknown tip suite ${name}`);
  return suite;
}

// The commit a tip suite run tests, from its name; '' when it is not one of the suite's runs.
function testedSha(suite, run) {
  const title = run.display_title || '';
  const sha = title.startsWith(suite.title) ? title.slice(suite.title.length) : '';
  return /^[0-9a-f]{40}$/.test(sha) ? sha : '';
}

// 'pass', 'fail', 'skipped' (the job was skipped: no verdict, but see DEFERRED_GRACE_MS), null (no
// verdict), or undefined (not read: the tick's budget is spent). Callers treat 'skipped' as no verdict.
// `reads` counts job listings.
async function verdict({ github, owner, repo, run, reads, suite = SUITES.swift }) {
  if (run.status !== 'completed') return null;
  // Even a successful run is read: a run whose suite job was skipped tested nothing.
  if (reads.count >= MAX_JOB_READS) return undefined;
  reads.count += 1;
  const { data } = await github.rest.actions.listJobsForWorkflowRun({
    owner, repo, run_id: run.id, filter: 'latest', per_page: 100,
  });
  const job = (data.jobs || []).find((j) => j.name === suite.job);
  if (!job || job.status !== 'completed') return null;
  if (reads.tested) {
    reads.tested.set(run.id, (job.steps || []).some((s) => PACKAGE_TESTS_STEP.test(s.name || '')
      && (s.conclusion === 'success' || s.conclusion === 'failure')));
  }
  if (job.conclusion === 'skipped') return 'skipped';
  if (job.conclusion === 'success') return 'pass';
  if (job.conclusion !== 'failure') return null;
  const failed = (job.steps || []).filter((s) => s.conclusion === 'failure');
  return failed.some((s) => VERDICT_STEP.test(s.name)) ? 'fail' : null;
}

async function plan({ github, context, now = Date.now(), suite: requested }) {
  const name = requested || 'swift';
  const suite = suiteOf(name);
  const { owner, repo } = context.repo;
  const { data: ref } = await github.rest.git.getRef({ owner, repo, ref: `heads/${SOURCE}` });
  const tip = ref.object.sha;
  const { data } = await github.rest.actions.listWorkflowRuns({
    owner, repo, workflow_id: WORKFLOW, event: 'workflow_dispatch', branch: SOURCE, per_page: 100,
  });
  const runs = (data.workflow_runs || []).filter((r) => testedSha(suite, r))
    .sort((a, b) => Date.parse(b.created_at) - Date.parse(a.created_at));
  const stale = [];
  const out = (action, reason, base = '', since = '') => ({
    action, reason: stale.length ? `${reason} (${stale.join('; ')})` : reason, tip, base, since, suite: name,
  });

  // tested: run id -> whether its package test step ran (verdict() fills it as it reads a job).
  const reads = { count: 0, tested: new Map() };
  // The Swift suite's newest verdict run whose package tests ran: the suites changed since then run first.
  const ranTests = (v, run) => (v === 'pass' || v === 'fail') && reads.tested.get(run.id) === true;
  for (const going of runs.filter((r) => r.status !== 'completed')) {
    const age = now - Date.parse(going.created_at);
    const held = `run ${going.id} on ${testedSha(suite, going)} is in flight`;
    if (age < STALE_INFLIGHT_MS || reads.count >= MAX_JOB_READS) return out('skip', held);
    reads.count += 1;
    const { data: jobs } = await github.rest.actions.listJobsForWorkflowRun({
      owner, repo, run_id: going.id, filter: 'latest', per_page: 100,
    });
    const job = (jobs.jobs || []).find((j) => j.name === suite.job);
    if (job && !['queued', 'waiting', 'pending', 'requested'].includes(job.status)) return out('skip', held);
    stale.push(`run ${going.id} on ${testedSha(suite, going)} sat ${going.status} ${Math.round(age / 60000)} min `
      + `with no runner on ${suite.job}; treated as stale`);
  }
  const recent = runs.find((r) => now - Date.parse(r.created_at) < MIN_GAP_MS);
  if (recent) return out('skip', `run ${recent.id} started less than 25 minutes ago`);

  const onTip = runs.filter((r) => testedSha(suite, r) === tip);
  if (onTip.length) {
    for (const run of onTip) {
      const v = await verdict({ github, owner, repo, run, reads, suite });
      if (v === 'skipped' && suite.deferrable && now - Date.parse(run.created_at) < DEFERRED_GRACE_MS) {
        return out('skip', `run ${run.id} skipped ${suite.job} while its tree publishes; its same-tree run follows`);
      }
      if (v && v !== 'skipped') return out('skip', `the tip has a ${suite.job} verdict (${v}) in run ${run.id}`);
    }
    if (onTip.length >= MAX_ATTEMPTS) {
      return out('skip', `${onTip.length} runs on the tip gave no ${suite.job} verdict; not retrying`);
    }
    let since = '';
    if (suite.priorityInput) {
      for (const run of runs.filter((r) => testedSha(suite, r) !== tip)) {
        const v = await verdict({ github, owner, repo, run, reads, suite });
        if (v === undefined) break;
        if (ranTests(v, run)) { since = testedSha(suite, run); break; }
      }
    }
    return out('dispatch', `retry: ${onTip.length} run(s) on the tip gave no ${suite.job} verdict`, '', since);
  }

  // The base to diff from: the last green, else (a red streak, or one longer than the read
  // budget) the newest run with a red verdict, so a red base is not re-run on a change that
  // does not reach the suite. No run with a verdict at all: dispatch.
  let green = '';
  let red = '';
  // The newest verdict of either kind: the everyLandings floor counts from it, so a red periodic run
  // after the last green does not make every later tick dispatch again.
  let latest = '';
  // The suites changed since the newest verdict run whose package tests ran go first (dispatch()); the daemon
  // suite has no such order. A pass whose job ran ran them, so the loop's green stop never comes before it (a pass
  // reused from an earlier run skipped every step: since is then older or empty, never wrong).
  let since = '';
  for (const run of runs) {
    const v = await verdict({ github, owner, repo, run, reads, suite });
    if (v === undefined) break;
    if (!latest && (v === 'pass' || v === 'fail')) latest = testedSha(suite, run);
    if (suite.priorityInput && !since && ranTests(v, run)) since = testedSha(suite, run);
    if (v === 'pass') { green = testedSha(suite, run); break; }
    // A deferred run of an older sha (its same-tree run may still come) is no verdict here.
    if (v === 'fail' && !red) red = testedSha(suite, run);
  }
  const base = green || red;
  if (!base) return out('dispatch', `no tip suite run with a ${suite.job} verdict found`);
  const { data: cmp } = await github.rest.repos.compareCommitsWithBasehead({
    owner, repo, basehead: `${base}...${tip}`, per_page: 1,
  });
  const what = green ? 'the last green' : 'the last red';
  if (cmp.status === 'identical') return out('skip', `the tip is ${what} commit`, base, since);
  if (cmp.status !== 'ahead') return out('dispatch', `${what} ${base} is not an ancestor of the tip`, base, since);
  if (suite.everyLandings) {
    let floor = { sha: base, by: cmp.ahead_by };
    if (latest && latest !== base) {
      const { data: last } = await github.rest.repos.compareCommitsWithBasehead({
        owner, repo, basehead: `${latest}...${tip}`, per_page: 1,
      });
      if (last.status === 'identical') return out('skip', `the tip is the newest ${suite.job} verdict's commit`, base);
      // Not an ancestor (a force push): the floor counts from the green, as before.
      if (last.status === 'ahead') floor = { sha: latest, by: last.ahead_by };
    }
    if (floor.by >= suite.everyLandings) {
      return out('dispatch', `the tip is ${floor.by} commits past the newest verdict ${floor.sha}`, base);
    }
  }
  return out('route', `diff ${what} ${base} with the tip`, base, since);
}

// The CmuxNext test suites whose files changed (added, modified or renamed; a removed file's suite is gone)
// from `since` to `tip`, sorted, and a note for the tick's log. None when there is no earlier verdict, it is
// not an ancestor of the tip, GitHub cannot compare them, or more than MAX_PRIORITY_SUITES changed.
async function changedSuites({ github, owner, repo, since, tip }) {
  if (!SHA.test(since || '') || !SHA.test(tip || '')) return { names: [], note: 'no earlier tip suite verdict' };
  if (since === tip) return { names: [], note: 'the tip is the newest verdict commit' };
  let data;
  try {
    ({ data } = await github.rest.repos.compareCommitsWithBasehead({
      owner, repo, basehead: `${since}...${tip}`, per_page: 1,
    }));
  } catch (error) {
    return { names: [], note: `cannot compare ${since} with the tip: ${error.message}` };
  }
  if (data.status !== 'ahead') return { names: [], note: `${since} is not an ancestor of the tip (${data.status})` };
  const files = data.files || [];
  const names = new Set();
  for (const file of files) {
    const match = file.status === 'removed' ? null : TEST_FILE.exec(file.filename || '');
    if (!match || OWN_STEP_TARGETS.has(match[1]) || OWN_STEP_SUITES.has(match[2])) continue;
    if (OWN_SHARD_FAMILIES.some(([target, prefix]) => match[1] === target && match[2].startsWith(prefix))) continue;
    names.add(match[2]);
  }
  const sorted = [...names].sort();
  const partial = files.length >= COMPARE_FILES_CAP ? `; GitHub listed only ${files.length} changed files` : '';
  if (sorted.length > MAX_PRIORITY_SUITES) {
    return { names: [], note: `${sorted.length} suites changed since ${since}, over ${MAX_PRIORITY_SUITES}: none first${partial}` };
  }
  return { names: sorted, note: `${sorted.length} suite(s) changed since ${since}${partial}` };
}

// The commit of the newest finished tip Swift suite run whose package tests ran ('' when none is found within
// MAX_JOB_READS job reads): what dispatch() lists the changed suites from when its caller's plan names none.
async function prioritySince({ github, owner, repo }) {
  const suite = SUITES.swift;
  const { data } = await github.rest.actions.listWorkflowRuns({
    owner, repo, workflow_id: WORKFLOW, event: 'workflow_dispatch', branch: SOURCE, per_page: 100,
  });
  const runs = (data.workflow_runs || []).filter((r) => r.status === 'completed' && testedSha(suite, r))
    .sort((a, b) => Date.parse(b.created_at) - Date.parse(a.created_at));
  const reads = { count: 0, tested: new Map() };
  for (const run of runs) {
    const v = await verdict({ github, owner, repo, run, reads, suite });
    if (v === undefined) break;
    if ((v === 'pass' || v === 'fail') && reads.tested.get(run.id) === true) return testedSha(suite, run);
  }
  return '';
}

// Asks cmux-next.yml for the suite's run on the feat-cmux-next tip. The Swift suite's run takes the suites
// changed since `since` first: the plan's newest run that ran its package tests, or with none given (HQ's
// dispatcher, whose plan does not compute it) prioritySince()'s.
async function dispatch({ github, context, suite: requested, core, tip = '', since, now = Date.now() }) {
  const name = requested || 'swift';
  const suite = suiteOf(name);
  const { owner, repo } = context.repo;
  const inputs = { [suite.input]: 'true' };
  let head = tip;
  if (suite.priorityInput) {
    // The run tests the branch head when GitHub takes the dispatch, which can be many minutes past the plan's
    // tip (its job reads wait out rate limits): list the suites changed up to the head read now.
    try {
      const { data: ref } = await github.rest.git.getRef({ owner, repo, ref: `heads/${SOURCE}` });
      head = ref.object.sha;
    } catch (error) {
      if (core) core.warning(`cannot read the ${SOURCE} head (${error.message}): suites changed up to the plan's tip`);
    }
    let from = since;
    if (from === undefined || from === null) {
      try {
        from = await prioritySince({ github, owner, repo });
      } catch (error) {
        from = '';
        if (core) core.warning(`cannot find the newest tip suite run that ran its package tests: ${error.message}`);
      }
    }
    const { names, note } = await changedSuites({ github, owner, repo, since: from, tip: head });
    if (core) core.notice(`suites first: ${names.length ? names.join(', ') : 'none'} (${note})`);
    if (names.length) inputs[suite.priorityInput] = names.join(',');
  }
  // Planning and dispatch are separate API calls. A second dispatcher can create the same exact-head
  // run after plan() reads the list but before createWorkflowDispatch(). Admit only when that head has
  // no recent run. Older no-verdict runs remain eligible for the bounded retry logic in plan().
  if (!SHA.test(head || '')) {
    try {
      const { data: ref } = await github.rest.git.getRef({ owner, repo, ref: `heads/${SOURCE}` });
      head = ref.object.sha;
    } catch (error) {
      if (core) core.warning(`cannot read the ${SOURCE} head for dispatch admission (${error.message}); using the planned tip`);
    }
  }
  if (SHA.test(head || '')) {
    const { data } = await github.rest.actions.listWorkflowRuns({
      owner, repo, workflow_id: WORKFLOW, event: 'workflow_dispatch', branch: SOURCE, per_page: 100,
    });
    const recent = (data.workflow_runs || [])
      .filter((run) => testedSha(suite, run) === head && now - Date.parse(run.created_at) < MIN_GAP_MS)
      .sort((a, b) => Date.parse(b.created_at) - Date.parse(a.created_at))[0];
    if (recent) {
      if (core) core.notice(`skip dispatch: ${suite.job} run ${recent.id} already covers ${head}`);
      return false;
    }
  }
  const create = (with_) => github.rest.actions.createWorkflowDispatch({
    owner, repo, workflow_id: WORKFLOW,
    // Fully qualified: a tag named feat-cmux-next must never be picked.
    ref: `refs/heads/${SOURCE}`,
    inputs: with_,
  });
  try {
    try {
      await create(inputs);
    } catch (error) {
      // feat-cmux-next's cmux-next.yml does not take the priority input yet: run the suite without it.
      const priority = suite.priorityInput;
      if (!(priority && priority in inputs && error.status === 422 && /Unexpected inputs provided/.test(error.message || '')
            && (error.message || '').includes(priority))) throw error;
      if (core) core.warning(`feat-cmux-next's ${WORKFLOW} refused ${priority}: ${error.message}; dispatching without it`);
      const without = { ...inputs };
      delete without[priority];
      await create(without);
    }
  } catch (error) {
    // The tip's cmux-next.yml does not take the input yet (it lands on feat-cmux-next separately):
    // a warning, not a red tick. The Swift suite's input is long there; its refusal stays an error.
    // GitHub answers an input the workflow does not declare with 422 `Unexpected inputs provided:
    // ["tip_daemon_suite"]`; any other 422 (a bad ref, a disabled workflow) is a real failure.
    if (name !== 'swift' && error.status === 422 && /Unexpected inputs provided/.test(error.message || '')
        && (error.message || '').includes(suite.input)) {
      if (core) core.warning(`feat-cmux-next's ${WORKFLOW} refused ${suite.input}: ${error.message}`);
      return false;
    }
    throw error;
  }
  return true;
}

module.exports = {
  plan, dispatch, verdict, testedSha, changedSuites, prioritySince, SUITES, MIN_GAP_MS, MAX_ATTEMPTS, DEFERRED_GRACE_MS,
  STALE_INFLIGHT_MS, SWIFT_JOB, MAX_PRIORITY_SUITES,
};
