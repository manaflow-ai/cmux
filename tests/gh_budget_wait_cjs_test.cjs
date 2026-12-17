// Drives scripts/ci/gh_budget_wait.cjs against a fake octokit (run by tests/test_gh_budget_wait.py).
// 2026-11-20: cmux NEXT resource budget dispatcher run 44710255073 died on an octokit
// "HttpError: API rate limit exceeded for installation" in its github-script step.
'use strict';

const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { install, classify, logOn, callLine, expandRoute, paceAllowed, paceSecondsAhead } = require('../scripts/ci/gh_budget_wait.cjs');

function httpError(status, message, headers = {}) {
  const error = new Error(message);
  error.status = status;
  error.response = { status, headers };
  return error;
}

// A fake octokit: hook.wrap keeps the wrapper; request() runs it around `respond`.
function fakeGithub(failures) {
  const calls = [];
  let wrapper = null;
  const github = {
    hook: { wrap: (name, fn) => { assert.strictEqual(name, 'request'); wrapper = fn; } },
    async request(options) {
      const inner = async (opts) => {
        calls.push(`${opts.method} ${opts.url}`);
        const next = failures.shift();
        if (next) throw next;
        return { status: 200, data: { ok: true } };
      };
      return wrapper ? wrapper(inner, options) : inner(options);
    },
  };
  return { github, calls };
}

function fakeSpare(failures) {
  const calls = [];
  return {
    calls,
    async request(options) {
      calls.push(options);
      const next = failures.shift();
      if (next) throw next;
      return { status: 200, data: { spare: true } };
    },
  };
}

function harness(failures, env = {}, spare = undefined, random = () => 0, readPool = async () => null) {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gh-budget-wait-js-'));
  const { github, calls } = fakeGithub(failures);
  const slept = [];
  const notes = { notice: [], error: [] };
  const core = { notice: (m) => notes.notice.push(m), error: (m) => notes.error.push(m) };
  install({
    github, core,
    env: { RUNNER_TEMP: tmp, ...env },
    sleep: async (ms) => { slept.push(ms / 1000); },
    now: () => 1_000_000,
    spare,
    random,
    logOpen: false,
    readPool,
  });
  const waited = () => {
    const file = path.join(tmp, 'gh-budget-wait', 'waited');
    return fs.existsSync(file) ? Number(fs.readFileSync(file, 'utf8')) : 0;
  };
  return { github, calls, slept, notes, waited, cleanup: () => fs.rmSync(tmp, { recursive: true, force: true }) };
}

const req = { method: 'POST', url: '/repos/o/r/actions/workflows/w.yml/dispatches' };
const tests = [];
const test = (name, fn) => tests.push([name, fn]);

test('classify', () => {
  assert.strictEqual(classify(httpError(403, 'API rate limit exceeded for installation ID 1')), 'rate');
  assert.strictEqual(classify(httpError(403, 'Forbidden', { 'x-ratelimit-remaining': '0' })), 'rate');
  assert.strictEqual(classify(httpError(429, 'Too Many Requests')), 'rate');
  assert.strictEqual(classify(httpError(500, 'Failed to run workflow dispatch')), 'server');
  assert.strictEqual(classify(httpError(403, 'Resource not accessible by integration')), null);
  assert.strictEqual(classify(httpError(404, 'Not Found')), null);
});

test('an installation-quota 403 waits for x-ratelimit-reset, then succeeds', async () => {
  const h = harness([httpError(403, 'API rate limit exceeded for installation ID 1',
    { 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': String(1_000_000 + 120) })]);
  const result = await h.github.request(req);
  assert.strictEqual(result.status, 200);
  assert.deepStrictEqual(h.slept, [125]);
  assert.strictEqual(h.calls.length, 2);
  assert.strictEqual(h.waited(), 125);
  h.cleanup();
});

test('waiters released at one reset wake spread over GH_BUDGET_WAIT_SPREAD_SECONDS', async () => {
  const refusal = () => httpError(403, 'API rate limit exceeded for installation ID 1',
    { 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': String(1_000_000 + 120) });
  const last = harness([refusal()], {}, undefined, () => 0.999999);
  await last.github.request(req);
  assert.deepStrictEqual(last.slept, [425]);
  last.cleanup();
  const narrow = harness([refusal()], { GH_BUDGET_WAIT_SPREAD_SECONDS: '60' }, undefined, () => 0.5);
  await narrow.github.request(req);
  assert.deepStrictEqual(narrow.slept, [155]);
  narrow.cleanup();
});

test('a retry-after (secondary limit) waits as sent, with no reset spread', async () => {
  // Run 46244380985: cmux-bot answered a secondary-limit 403 with 11,191 core calls left.
  const h = harness([httpError(403, 'You have exceeded a secondary rate limit',
    { 'retry-after': '60', 'x-ratelimit-remaining': '11191' })], {}, undefined, () => 0.999999);
  await h.github.request(req);
  assert.deepStrictEqual(h.slept, [61]);
  h.cleanup();
});

test('retry-after wins over the reset', async () => {
  const h = harness([httpError(403, 'You have exceeded a secondary rate limit', { 'retry-after': '30' })]);
  await h.github.request(req);
  assert.deepStrictEqual(h.slept, [31]);
  h.cleanup();
});

test('a refusal with no reset backs off 60, 120', async () => {
  const h = harness([httpError(403, 'API rate limit exceeded for installation'), httpError(429, 'Too Many Requests')]);
  await h.github.request(req);
  assert.deepStrictEqual(h.slept, [60, 120]);
  h.cleanup();
});

test('a reset past the cap fails at once, loud', async () => {
  const h = harness([httpError(403, 'API rate limit exceeded for installation',
    { 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': String(1_000_000 + 3000) })], { GH_BUDGET_WAIT_MAX_SECONDS: '900' });
  await assert.rejects(h.github.request(req), /rate limit exceeded/);
  assert.deepStrictEqual(h.slept, []);
  assert.strictEqual(h.calls.length, 1);
  assert.match(h.notes.error[0], /past this job's 900s left to wait/);
  h.cleanup();
});

test('a 5xx backs off 10, 20, 40 and fails loud after its tries', async () => {
  const fails = Array.from({ length: 5 }, () => httpError(500, 'Failed to run workflow dispatch'));
  const h = harness(fails);
  await assert.rejects(h.github.request(req), /Failed to run workflow dispatch/);
  assert.deepStrictEqual(h.slept, [10, 20, 40]);
  assert.strictEqual(h.calls.length, 4);
  assert.match(h.notes.error[0], /server error 500 \(try 4 of 4\); failing/);
  h.cleanup();
});

test('the job total bounds every wait', async () => {
  const fails = Array.from({ length: 5 }, () => httpError(502, 'Bad Gateway'));
  const h = harness(fails, { GH_BUDGET_WAIT_MAX_SECONDS: '25' });
  await assert.rejects(h.github.request(req), /Bad Gateway/);
  assert.deepStrictEqual(h.slept, [10, 15]);
  assert.match(h.notes.error[0], /25s of waiting is spent/);
  h.cleanup();
});

const dry = () => httpError(403, 'API rate limit exceeded for installation ID 1',
  { 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': String(1_000_000 + 600) });
const read = { method: 'GET', url: '/repos/{owner}/{repo}/git/ref/{ref}', owner: 'o', repo: 'r', ref: 'heads/x', request: { hook: 'first client' } };

test('a bounded optional GET returns the first error without sleeping or dropping its signal on a spare', async () => {
  for (const error of [dry(), httpError(502, 'Bad Gateway')]) {
    const spare = fakeSpare([]);
    const h = harness([error], {}, spare);
    try {
      const request = { ...read.request, signal: AbortSignal.timeout(5000), skipQuotaWait: true };
      await assert.rejects(h.github.request({ ...read, request }), e => e === error);
      assert.deepStrictEqual(h.slept, []);
      assert.strictEqual(h.calls.length, 1);
      assert.strictEqual(spare.calls.length, 0);
    } finally {
      h.cleanup();
    }
  }
});

test('a rate-limited GET is read on the spare token, with no wait', async () => {
  const spare = fakeSpare([]);
  const h = harness([dry()], {}, spare);
  const result = await h.github.request(read);
  assert.deepStrictEqual(result.data, { spare: true });
  assert.deepStrictEqual(h.slept, []);
  assert.strictEqual(h.calls.length, 1);
  assert.strictEqual(spare.calls.length, 1);
  assert.strictEqual(spare.calls[0].request, undefined, 'the first client\'s hook must not ride along');
  assert.strictEqual(spare.calls[0].ref, 'heads/x');
  h.cleanup();
});

test('a spare that is dry too falls back to the wait, once', async () => {
  const spare = fakeSpare([dry()]);
  const h = harness([dry(), dry()], {}, spare);
  const result = await h.github.request(read);
  assert.deepStrictEqual(result.data, { ok: true });
  assert.deepStrictEqual(h.slept, [605, 605]);
  assert.strictEqual(spare.calls.length, 1);
  h.cleanup();
});

test('the pace line: 200 at the open, then 80 a minute, the limit at the reset', () => {
  const reset = 1_000_000 + 3600;
  assert.strictEqual(paceAllowed({ limit: 5000, used: 0, reset }, 1_000_000), 200);
  assert.strictEqual(paceAllowed({ limit: 5000, used: 0, reset }, 1_000_000 + 60), 280);
  assert.strictEqual(paceAllowed({ limit: 5000, used: 0, reset }, reset), 5000);
  // 2,659 used 5 minutes in (the 03:55:26Z hour): 2,059 ahead, 25.7 minutes at 80 a minute.
  assert.strictEqual(Math.round(paceSecondsAhead({ limit: 5000, used: 2659, reset }, 1_000_000 + 300)), 1544);
  assert.strictEqual(paceSecondsAhead({ limit: 5000, used: 600, reset }, 1_000_000 + 300), 0);
  // Never past the reset.
  assert.strictEqual(paceSecondsAhead({ limit: 5000, used: 5000, reset }, reset - 10), 10);
});

test('after a rate-limit wait, a step ahead of pace sleeps to the line before trying again', async () => {
  const reset = 1_000_000 + 3600; // the hour opened at now
  const pools = [{ limit: 5000, used: 280, reset }, { limit: 5000, used: 200, reset }];
  const reads = [];
  const h = harness([httpError(403, 'API rate limit exceeded for installation ID 1')], {}, undefined, () => 0,
    async (request, options) => { reads.push(options.url); return pools.shift(); });
  const result = await h.github.request(req);
  assert.strictEqual(result.status, 200);
  // 60 s backoff, then 80 calls ahead = 60 s to the line.
  assert.deepStrictEqual(h.slept, [60, 60]);
  assert.strictEqual(h.waited(), 120);
  assert.strictEqual(reads.length, 2);
  assert.ok(h.notes.notice.some((m) => m.startsWith('job-token-pace: gh-budget-wait-js ') && m.endsWith('waited=60')));
  h.cleanup();
});

test('the pace wait is bounded by 600 s and the job total', async () => {
  const reset = 1_000_000 + 3600;
  const dry = async () => ({ limit: 5000, used: 4000, reset });
  const capped = harness([httpError(403, 'API rate limit exceeded for installation ID 1')], {}, undefined, () => 0, dry);
  await capped.github.request(req);
  assert.deepStrictEqual(capped.slept, [60, 600]);
  capped.cleanup();
  const short = harness([httpError(403, 'API rate limit exceeded for installation ID 1')],
    { GH_BUDGET_WAIT_MAX_SECONDS: '100' }, undefined, () => 0, dry);
  await short.github.request(req);
  assert.deepStrictEqual(short.slept, [60, 40]);
  short.cleanup();
});

test('a server error does not ask the pace', async () => {
  let reads = 0;
  const h = harness([httpError(502, 'Bad Gateway')], {}, undefined, () => 0, async () => { reads += 1; return null; });
  await h.github.request(req);
  assert.strictEqual(reads, 0);
  h.cleanup();
});

test('the default pool read uses the inner request, and an unreadable pool is on pace', async () => {
  const { github, calls } = fakeGithub([httpError(403, 'API rate limit exceeded for installation ID 1'),
    httpError(500, 'rate_limit down')]);
  const slept = [];
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gh-budget-wait-js-'));
  install({ github, core: { notice() {}, error() {} }, env: { RUNNER_TEMP: tmp },
    sleep: async (ms) => { slept.push(ms / 1000); }, now: () => 1_000_000, random: () => 0 });
  const result = await github.request(req);
  assert.strictEqual(result.status, 200);
  assert.deepStrictEqual(calls, [`${req.method} ${req.url}`, 'GET /rate_limit', `${req.method} ${req.url}`]);
  assert.deepStrictEqual(slept, [60]);
  fs.rmSync(tmp, { recursive: true, force: true });
});

test('a write never moves to the spare token', async () => {
  const spare = fakeSpare([]);
  const h = harness([dry()], {}, spare);
  await h.github.request(req);
  assert.strictEqual(spare.calls.length, 0);
  assert.deepStrictEqual(h.slept, [605]);
  h.cleanup();
});

test('a server error does not use the spare token', async () => {
  const spare = fakeSpare([]);
  const h = harness([httpError(502, 'Bad Gateway')], {}, spare);
  await h.github.request(read);
  assert.strictEqual(spare.calls.length, 0);
  assert.deepStrictEqual(h.slept, [10]);
  h.cleanup();
});

test('another failure is not retried', async () => {
  const h = harness([httpError(404, 'Not Found')]);
  await assert.rejects(h.github.request(req), /Not Found/);
  assert.deepStrictEqual(h.slept, []);
  assert.strictEqual(h.calls.length, 1);
  h.cleanup();
});

// 2026-11-29: github-script calls were invisible to the API call log, and refused calls were never counted.
function lineHarness(failures, { logOpen, env = {}, spare } = {}) {
  const lines = [];
  const { github, calls } = fakeGithub(failures);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gh-budget-lines-'));
  install({
    github, spare, logOpen, write: (text) => lines.push(text), readPool: async () => null,
    core: { notice() {}, error() {} },
    env: { RUNNER_TEMP: dir, GH_BUDGET_WAIT_SPREAD_SECONDS: '0', GITHUB_WORKFLOW: 'Risk tier', GITHUB_JOB: 'label', 'INPUT_GITHUB-TOKEN': 'ghs_example', ...env },
    sleep: async () => {}, now: () => 1000,
  });
  return { github, calls, lines, cleanup: () => fs.rmSync(dir, { recursive: true, force: true }) };
}

test('inside the log window each request writes one gh-call line in sitecustomize.py\'s fields', async () => {
  const h = lineHarness([], { logOpen: true });
  await h.github.request({ method: 'GET', url: '/repos/o/r/pulls/123/files?per_page=100' });
  assert.strictEqual(h.lines.length, 1, h.lines);
  const fields = h.lines[0].split('\t');
  assert.strictEqual(fields.length, 9, h.lines[0]);
  assert.deepStrictEqual([fields[0], fields[2], fields[3]], ['gh-call', 'Risk tier', 'label']);
  const fp = require('crypto').createHash('sha256').update('ghs_example').digest('hex').slice(0, 8);
  assert.strictEqual(fields[8], `GET /repos/o/r/pulls/{n}/files 200 [js tok=${fp}]`);
  assert.ok(!h.lines[0].includes('ghs_example'));
  h.cleanup();
});

test('the call line carries the response\'s rate-limit headers', () => {
  const text = callLine({ env: {}, method: 'post', url: 'https://api.github.com/graphql', status: 200, tok: 'abcd1234',
    headers: { 'x-ratelimit-resource': 'graphql', 'x-ratelimit-used': '12', 'x-ratelimit-remaining': '4988', 'x-ratelimit-reset': '1795297923' } });
  assert.deepStrictEqual(text.split('\t').slice(4), ['graphql', '12', '4988', '1795297923', 'GRAPHQL /graphql 200 [js tok=abcd1234]']);
});

test('outside the log window no gh-call line is written', async () => {
  const h = lineHarness([], { logOpen: false });
  await h.github.request(read);
  assert.deepStrictEqual(h.lines, []);
  h.cleanup();
});

test('every rate refusal writes one gh-refused line, even outside the log window', async () => {
  const h = lineHarness([
    httpError(403, 'You have exceeded a secondary rate limit', { 'retry-after': '1', 'x-ratelimit-remaining': '11191' }),
    httpError(403, 'API rate limit exceeded for installation', { 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': '1001' }),
  ], { logOpen: false });
  await h.github.request(read);
  assert.strictEqual(h.lines.length, 2, h.lines);
  assert.deepStrictEqual(h.lines.map((l) => l.split('\t')[0]), ['gh-refused', 'gh-refused']);
  assert.deepStrictEqual(h.lines.map((l) => l.split('\t').slice(4, 6)), [['403', 'secondary'], ['403', 'primary']]);
  h.cleanup();
});

test('refusals and spare-token calls log the filled-in path, and the spare token\'s failures count too', async () => {
  const spare = fakeSpare([httpError(403, 'API rate limit exceeded for installation', { 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': '1001' })]);
  const h = lineHarness([
    httpError(403, 'API rate limit exceeded for installation', { 'x-ratelimit-remaining': '0', 'x-ratelimit-reset': '1001' }),
  ], { logOpen: true, spare });
  await h.github.request({ method: 'GET', url: '/repos/{owner}/{repo}/pulls/{pull_number}', owner: 'o', repo: 'r', pull_number: 5 });
  const kinds = h.lines.map((l) => l.split('\t')[0]);
  // first token: gh-call + gh-refused; spare: gh-call + gh-refused; then the retry on the first token succeeds.
  assert.deepStrictEqual(kinds, ['gh-call', 'gh-refused', 'gh-call', 'gh-refused', 'gh-call'], h.lines);
  for (const l of h.lines) assert.ok(l.includes('GET /repos/o/r/pulls/{n}'), l);
  h.cleanup();
});

test('a line that fails to build never re-sends the request', async () => {
  let sent = 0;
  let wrapper;
  const github = {
    hook: { wrap: (_name, fn) => { wrapper = fn; } },
    request: (options) => wrapper(async () => {
      sent += 1;
      return { status: 200, data: {}, get headers() { throw new Error('boom'); } };
    }, options),
  };
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gh-budget-lines-'));
  install({ github, logOpen: true, write: () => {}, core: { notice() {}, error() {} }, env: { RUNNER_TEMP: dir }, sleep: async () => {}, now: () => 1000 });
  const answer = await github.request(read);
  assert.strictEqual(answer.status, 200);
  assert.strictEqual(sent, 1, 'the request went out once');
  fs.rmSync(dir, { recursive: true, force: true });
});

test('a 404 is not a refusal', async () => {
  const h = lineHarness([httpError(404, 'Not Found')], { logOpen: false });
  await assert.rejects(h.github.request(req), /Not Found/);
  assert.deepStrictEqual(h.lines, []);
  h.cleanup();
});

test('the log is on unless API_CALL_LOG is off, as env.sh is', () => {
  assert.strictEqual(logOn({}), true);
  assert.strictEqual(logOn({ API_CALL_LOG: '' }), true);
  assert.strictEqual(logOn({ API_CALL_LOG: 'off' }), false);
  assert.strictEqual(logOn({ API_CALL_LOG: 'OFF' }), false);
});

test('octokit route templates are filled in before folding', () => {
  assert.strictEqual(expandRoute('/repos/{owner}/{repo}/pulls/{pull_number}', { owner: 'manaflow-ai', repo: 'cmux', pull_number: 67594 }), '/repos/manaflow-ai/cmux/pulls/67594');
  assert.strictEqual(expandRoute('/repos/{owner}/{repo}', { owner: 'a' }), '/repos/a/{repo}');
  const line = callLine({ env: {}, method: 'GET', url: '/repos/{owner}/{repo}/pulls/{pull_number}', status: 200, tok: 'abcd1234', options: { owner: 'manaflow-ai', repo: 'cmux', pull_number: 7 } });
  assert.ok(line.endsWith('GET /repos/manaflow-ai/cmux/pulls/{n} 200 [js tok=abcd1234]'), line);
});

(async () => {
  for (const [name, fn] of tests) {
    await fn();
    console.log(`ok ${name}`);
  }
})().catch((error) => {
  console.error(error);
  process.exit(1);
});
