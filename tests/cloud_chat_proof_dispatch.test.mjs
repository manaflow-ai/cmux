// node --test tests/cloud_chat_proof_dispatch.test.mjs
// Runs the script step of .github/workflows/cloud-chat-proof-nightly-dispatch.yml against an
// in-memory GitHub and a fake clock: a proof slower than the old 160 min wait, and one transient
// API error, must not file a red issue.
import { test, beforeEach, afterEach, after } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, mkdirSync, symlinkSync, rmSync, mkdtempSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { tmpdir } from 'node:os';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const workflowText = readFileSync(join(root, '.github/workflows/cloud-chat-proof-nightly-dispatch.yml'), 'utf8');
const apiWaitSeconds = Number(/^\s+GH_BUDGET_WAIT_MAX_SECONDS: "(\d+)"\s*$/m.exec(workflowText)[1]);
const workflowWorkspace = mkdtempSync(join(tmpdir(), 'cloud-chat-proof-workspace-'));
for (const agent of ['claude', 'codex']) {
  const checkout = join(workflowWorkspace, `.cloud-chat-proof-dispatch-${agent}`);
  mkdirSync(checkout, { recursive: true });
  symlinkSync(join(root, 'scripts'), join(checkout, 'scripts'), 'dir');
}
after(() => rmSync(workflowWorkspace, { recursive: true, force: true }));

test('the matrix isolates both checkouts and always has a GitHub token fallback', () => {
  assert.match(workflowText, /path: \.gh-budget-tooling-\$\{\{ matrix\.agent \}\}/);
  assert.match(workflowText, /path: \.cloud-chat-proof-dispatch-\$\{\{ matrix\.agent \}\}/);
  assert.match(workflowText, /run: bash \.gh-budget-tooling-\$\{\{ matrix\.agent \}\}\/scripts\/ci\/gh_budget_wait\.sh --install/);
  assert.match(workflowText, /FALLBACK_TOKEN: \$\{\{ github\.token \}\}/);
  assert.match(workflowText, /import\(`\$\{process\.env\.GITHUB_WORKSPACE\}\/\.cloud-chat-proof-dispatch-\$\{process\.env\.AGENT\}\/scripts\/ci\/cloud_chat_proof_dispatch\.mjs`\)/);
});

// The `script: |` block of the workflow's one github-script step.
function workflowScript() {
  const lines = workflowText.split('\n');
  const start = lines.findIndex((l) => /^\s+script: \|\s*$/.test(l));
  assert.ok(start >= 0, 'the workflow has a github-script step');
  const indent = lines[start].search(/\S/);
  const body = [];
  for (const line of lines.slice(start + 1)) {
    if (line.trim() && line.search(/\S/) <= indent) break;
    body.push(line);
  }
  return body.join('\n');
}

const AsyncFunction = Object.getPrototypeOf(async () => {}).constructor;

// A fake clock: every setTimeout fires at once and moves Date.now by its delay.
let clock;
const realSetTimeout = globalThis.setTimeout;
const realNow = Date.now;
beforeEach(() => {
  clock = Date.parse('2026-11-15T15:23:00Z');
  globalThis.setTimeout = (fn, ms = 0) => { clock += ms; queueMicrotask(fn); return 0; };
  Date.now = () => clock;
});
afterEach(() => {
  globalThis.setTimeout = realSetTimeout;
  Date.now = realNow;
});

function httpError(status, message = `HTTP ${status}`) {
  return Object.assign(new Error(message), { status });
}

// The proof run is created by the dispatch, takes `minutes` to finish, and ends in `conclusion`.
// `faults` maps a call name to the errors its next calls throw, in order.
// `rescue` cancels attempt 1 at `cancelAt` minutes and, when `rerunAfter` is set, re-runs it that many
// minutes later as attempt 2, which then takes `minutes` (owned_pool_rescue.py's cancel and re-run).
function fakeGitHub({ minutes = 30, conclusion = 'success', openIssue = null, faults = {}, dispatchStartsRun = true, rescue = null } = {}) {
  const calls = { dispatch: 0, created: [], comments: [], closed: [] };
  let run = null;
  const fault = (name) => {
    const queue = faults[name];
    if (queue && queue.length) throw queue.shift();
  };
  const runView = () => {
    if (rescue) {
      const cancelAt = run.startedAt + rescue.cancelAt * 60_000;
      if (clock < cancelAt) return { ...run, run_attempt: 1, status: 'in_progress', conclusion: null };
      if (rescue.rerunAfter === undefined || clock < cancelAt + rescue.rerunAfter * 60_000) {
        return { ...run, run_attempt: 1, status: 'completed', conclusion: 'cancelled' };
      }
      const done = clock >= cancelAt + (rescue.rerunAfter + minutes) * 60_000;
      return { ...run, run_attempt: 2, status: done ? 'completed' : 'in_progress', conclusion: done ? conclusion : null };
    }
    const done = clock >= run.startedAt + minutes * 60_000;
    return { ...run, status: done ? 'completed' : 'in_progress', conclusion: done ? conclusion : null };
  };
  const github = {
    rest: {
      actions: {
        async createWorkflowDispatch({ inputs }) {
          calls.dispatch++;
          if (dispatchStartsRun || calls.dispatch > 1) {
            run = run || {
              id: 7, html_url: 'https://github.com/o/r/actions/runs/7', startedAt: clock,
              display_title: `Cloud chat proof (published, ${inputs.agent}, from a folder) ${inputs.request_id}`,
            };
          }
          fault('dispatch');
          return { data: {} };
        },
        async listWorkflowRuns() {
          fault('list');
          return { data: { workflow_runs: run ? [runView()] : [] } };
        },
        async getWorkflowRun() {
          fault('get');
          return { data: runView() };
        },
      },
      search: {
        async issuesAndPullRequests() {
          fault('search');
          return { data: { items: openIssue ? [openIssue] : [] } };
        },
      },
      issues: {
        async create({ title, body }) { calls.created.push({ title, body }); return { data: { number: 99 } }; },
        async createComment({ issue_number, body }) { calls.comments.push({ issue_number, body }); return { data: {} }; },
        async update({ issue_number, state }) { if (state === 'closed') calls.closed.push(issue_number); return { data: {} }; },
      },
    },
  };
  return { github, calls };
}

async function runStep(github, agent = 'claude') {
  const core = { notices: [], failed: null, info() {}, notice(m) { this.notices.push(m); }, setFailed(m) { this.failed = m; } };
  const context = { repo: { owner: 'o', repo: 'r' }, runId: 42 };
  const env = { ...process.env, AGENT: agent, GITHUB_RUN_ATTEMPT: '1', GITHUB_WORKSPACE: workflowWorkspace };
  const fakeProcess = { ...process, env };
  await new AsyncFunction('github', 'context', 'core', 'process', workflowScript())(github, context, core, fakeProcess);
  return core;
}

test('a green proof slower than 160 min is green, and files nothing', async () => {
  const { github, calls } = fakeGitHub({ minutes: 230 });
  const core = await runStep(github);
  assert.equal(core.failed, null, core.notices.join('\n'));
  assert.deepEqual(calls.created, []);
});

test('a proof still running past its own worst case is red', async () => {
  const { github, calls } = fakeGitHub({ minutes: 600 });
  const core = await runStep(github);
  assert.match(core.failed, /still running past/);
  assert.equal(calls.created.length, 1);
});

test('a run cancelled and re-run by the pool rescue is judged by its re-run', async () => {
  // Run 48863134479: attempt 1 cancelled by cmux-bot at minute 4, attempt 2 started 11 s later.
  const { github, calls } = fakeGitHub({ minutes: 40, rescue: { cancelAt: 4, rerunAfter: 0.2 } });
  const core = await runStep(github);
  assert.equal(core.failed, null, core.notices.join('\n'));
  assert.deepEqual(calls.created, []);
});

test('a re-run that ends red is red with its own conclusion', async () => {
  const { github, calls } = fakeGitHub({ minutes: 10, conclusion: 'failure', rescue: { cancelAt: 4, rerunAfter: 1 } });
  const core = await runStep(github);
  assert.match(core.failed, /\) failure$/);
  assert.equal(calls.created.length, 1);
});

test('a cancel nobody re-runs is still red once the grace has passed', async () => {
  const proof = await import('../scripts/ci/cloud_chat_proof_dispatch.mjs');
  const { github, calls } = fakeGitHub({ rescue: { cancelAt: 4 } });
  const start = clock;
  const core = await runStep(github);
  assert.match(core.failed, /cancelled$/);
  assert.equal(calls.created.length, 1);
  assert.ok(clock - start < (4 + proof.RERUN_GRACE_MINUTES + 15) * 60_000, 'it does not wait out the whole proof window');
});

test('one server error while reading the run does not file a red issue', async () => {
  const { github, calls } = fakeGitHub({ faults: { get: [httpError(502, 'Bad Gateway')] } });
  const core = await runStep(github);
  assert.equal(core.failed, null, core.notices.join('\n'));
  assert.deepEqual(calls.created, []);
});

test('a rate limit while finding the run does not file a red issue', async () => {
  const { github, calls } = fakeGitHub({ faults: { list: [httpError(403, 'API rate limit exceeded')] } });
  const core = await runStep(github);
  assert.equal(core.failed, null, core.notices.join('\n'));
  assert.deepEqual(calls.created, []);
});

test('a dispatch whose answer was lost is not dispatched twice', async () => {
  const { github, calls } = fakeGitHub({ faults: { dispatch: [httpError(504, 'Gateway Timeout')] } });
  const core = await runStep(github);
  assert.equal(core.failed, null, core.notices.join('\n'));
  assert.equal(calls.dispatch, 1);
});

test('a real error is red, after no retries', async () => {
  const { github, calls } = fakeGitHub({ faults: { get: [httpError(404, 'Not Found')] } });
  const core = await runStep(github);
  assert.match(core.failed, /not read \(Not Found\)/);
  assert.equal(calls.created.length, 1);
});

test('a green run closes the open issue', async () => {
  const title = 'Cloud chat proof red: codex from a folder on the published NEXT DEV app';
  const { github, calls } = fakeGitHub({ openIssue: { number: 5, title } });
  const core = await runStep(github, 'codex');
  assert.equal(core.failed, null);
  assert.deepEqual(calls.closed, [5]);
});

test('the API budget covers an exhausted installation through a full reset', async () => {
  const { install } = createRequire(import.meta.url)('../scripts/ci/gh_budget_wait.cjs');
  const runnerTemp = mkdtempSync(join(tmpdir(), 'cloud-chat-proof-budget-'));
  const reset = Date.now() / 1000 + 3600;
  let request;
  try {
    install({
      github: { hook: { wrap(_event, hook) { request = hook; } } },
      core: { notice() {}, error() {} },
      env: { RUNNER_TEMP: runnerTemp, GH_BUDGET_WAIT_MAX_SECONDS: String(apiWaitSeconds) },
      random: () => 0.999999,
      readPool: async () => null,
      logOpen: false,
      write() {},
    });
    const response = await request(async () => {
      if (Date.now() / 1000 >= reset) return { status: 200 };
      const error = httpError(403, 'API rate limit exceeded for installation');
      error.response = { headers: {
        'x-ratelimit-remaining': '0',
        'x-ratelimit-reset': String(reset),
      } };
      throw error;
    }, { method: 'GET', url: '/repos/o/r/actions/runs/7' });
    assert.equal(response.status, 200);
    assert.equal(Date.now() / 1000, reset + 305);
  } finally {
    rmSync(runnerTemp, { recursive: true, force: true });
  }
});

test('the job timeout covers discovery, the proof, the API budget and the report', async () => {
  const proof = await import('../scripts/ci/cloud_chat_proof_dispatch.mjs');
  const timeout = Number(/^\s+timeout-minutes: (\d+)\s*$/m.exec(workflowText)[1]);
  const retryMinutes = proof.RETRY_DELAYS_MS.reduce((a, b) => a + b, 0) / 60_000;
  const findMinutes = (proof.FIND_TRIES * proof.FIND_INTERVAL_MS) / 60_000;
  assert.ok(proof.WAIT_MINUTES >= 10 + 5 + 120 + 120 + 5, 'the wait covers staging plus production');
  // A find, the wait and the report, each allowed one full retry sequence, plus setup and cleanup.
  const requiredMinutes = findMinutes + proof.WAIT_MINUTES + apiWaitSeconds / 60 + 3 * retryMinutes + 5;
  assert.ok(timeout >= requiredMinutes, `timeout-minutes ${timeout} < ${requiredMinutes}`);
});

test('the budget wrapper lets the rotating fallback see a rate-limited primary write', () => {
  assert.match(workflowScript(), /GH_BUDGET_WAIT_ATTEMPTS: '1'/);
  assert.match(workflowScript(), /budget\.install\(\{ github: fallback, core \}\)/);
});

test('an expired cmux-bot token mid-wait moves to github.token and the verdict still lands', async () => {
  const proof = await import('../scripts/ci/cloud_chat_proof_dispatch.mjs');
  const primary = fakeGitHub({ faults: { get: [httpError(401, 'Bad credentials')] } });
  // github.token sees the same repository; only the issue it files is told apart.
  const fallbackCreated = [];
  const fallback = { github: { rest: { ...primary.github.rest, issues: { ...primary.github.rest.issues, async create(a) { fallbackCreated.push(a); return { data: { number: 98 } }; } } } } };
  const result = await proof.prove({ github: primary.github, fallback: fallback.github, owner: 'o', repo: 'r', agent: 'claude', requestId: 'x' });
  assert.equal(result.error, undefined);
  // The report reuses the rotated client, so it never touches the expired token again.
  await proof.report({ owner: 'o', repo: 'r', agent: 'claude', green: false, verdict: 'failure', where: 'w', api: result.api });
  assert.equal(primary.calls.created.length, 0);
  assert.equal(fallbackCreated.length, 1);
});

test('a rate-limited cmux-bot token moves to github.token; a 404 does not', async () => {
  const proof = await import('../scripts/ci/cloud_chat_proof_dispatch.mjs');
  const used = [];
  const api = proof.rotating('primary', 'fallback');
  let first = true;
  const out = await api(async (c) => { used.push(c); if (first) { first = false; throw httpError(403, 'API rate limit exceeded for installation'); } return c; });
  assert.equal(out, 'fallback');
  const plain = proof.rotating('primary', 'fallback');
  await assert.rejects(plain(async () => { throw httpError(404, 'Not Found'); }), /Not Found/);
  assert.deepEqual(used, ['primary', 'fallback']);
});
