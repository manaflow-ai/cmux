// gh_budget_wait.sh's waits for an actions/github-script step's octokit.
//
//   if (process.env.GH_BUDGET_WAIT_JS) require(process.env.GH_BUDGET_WAIT_JS).install({ github, core });
//
// (gh_budget_wait.sh --install copies this file next to its gh wrapper and sets
// GH_BUDGET_WAIT_JS.) Every later request the step's `github` client sends, REST
// and paginate included, then waits through what a scheduled step must survive:
//
//   - a rate-limit refusal (403 or 429 saying so, or x-ratelimit-remaining 0):
//     waits GitHub's retry-after as sent (a secondary limit on one token's
//     burst: nothing else waits on that token's clock, so no spread), else an
//     exhausted budget's x-ratelimit-reset plus a random 0 to
//     GH_BUDGET_WAIT_SPREAD_SECONDS (default 300), so a reset does not release
//     every waiter at once,
//     else backs off 60, 120, 240, then 300 s (GitHub's secondary limit sends
//     no reset), at most GH_BUDGET_WAIT_ATTEMPTS tries (default 6);
//   - a GitHub server error (5xx): waits 10, 20, then 40 s, at most
//     GH_BUDGET_WAIT_5XX_ATTEMPTS tries (default 4).
//
// All waits in a job share gh_budget_wait.sh's ledger and its total,
// GH_BUDGET_WAIT_MAX_SECONDS (default 3600). A reset further away than the job
// has left to wait fails at once. A call that fails through every try is
// reported with core.error and rethrown. A refused or 5xx request is retried
// as is: the same call, with the same token, later.
//
// After a rate-limit wait, before trying again, the step asks the pace authority that gh_budget_wait.sh's
// waiters ask (github_token_pace.py, same line): GET /rate_limit (free) gives the hour's used and reset, and
// a step ahead of pace (used past 4% of the limit plus an even share of the rest since the hour opened: 200,
// then 80 a minute, on the 5,000 GITHUB_TOKEN pool) sleeps until the line reaches it, plus 0 to 30 s, at most
// 600 s and within the same job total. A pool that cannot be read is on pace. One line per pace read:
//   job-token-pace: gh-budget-wait-js at=EPOCH used=U allowed=A ahead=N waited=S
// Before this, only the shell waiters asked; a github-script step released at a reset tried again at once,
// spending at the hour's open with everyone else (2026-11-29: 2,659 calls in the first 5 minutes of the
// hour from 03:55:26Z, dry at 12.2, ci-token-budget-sampler.yml run 46219794657).
//
// install({ github, core, spare }): `spare` is a second client (getOctokit(OTHER_TOKEN)) with its own
// hourly budget. A rate-limited GET is sent once on it before any wait, and its answer is used when
// it gets one; when it too is refused (any failure), the wait runs as above. Writes never move to it.
// The nightly promote job waited 352 s, 491 s and 737 s on one dry budget (runs 45114240299 and
// 45112291910, 2026-11-23) while another token in the same job had reads left.
'use strict';

const fs = require('fs');
const path = require('path');

const RATE_LIMIT_TEXT = /rate limit exceeded|secondary rate limit|abuse detection|too many requests/i;

function intEnv(env, name, fallback) {
  const value = Number.parseInt(env[name] || '', 10);
  return Number.isFinite(value) && value >= 0 ? value : fallback;
}

function header(error, name) {
  const headers = (error && error.response && error.response.headers) || {};
  return headers[name] ?? headers[name.toLowerCase()];
}

// 'rate', 'server' or null for any other failure (never retried).
function classify(error) {
  const status = Number(error && error.status);
  const message = String((error && error.message) || '');
  if (status === 429) return 'rate';
  if (status === 403 && (RATE_LIMIT_TEXT.test(message) || String(header(error, 'x-ratelimit-remaining')) === '0' || header(error, 'retry-after') !== undefined)) {
    return 'rate';
  }
  if (status >= 500 && status <= 599) return 'server';
  return null;
}

// Seconds to wait before rate-limit try `tryNumber` + 1, whether it is a known reset, and whether
// waiters on it should wake spread out. Only an exhausted hourly budget's reset is spread: every job
// on that installation wakes at the same second. A retry-after is GitHub's own per-token wait (a
// secondary limit): Nightly decide-main run 46244380985 (2026-11-29 08:49:17Z) got one on cmux-bot
// with 11,191 core calls left, and the spread stretched its 61 s into 172 s.
function rateLimitWait(error, tryNumber, nowSeconds) {
  const retryAfter = Number.parseInt(header(error, 'retry-after') || '', 10);
  if (Number.isFinite(retryAfter) && retryAfter >= 0) return { seconds: retryAfter + 1, reset: true, spread: false };
  const reset = Number.parseInt(header(error, 'x-ratelimit-reset') || '', 10);
  if (String(header(error, 'x-ratelimit-remaining')) === '0' && Number.isFinite(reset) && reset > nowSeconds) {
    return { seconds: reset - nowSeconds + 5, reset: true, spread: true };
  }
  return { seconds: Math.min(60 * 2 ** (tryNumber - 1), 300), reset: false, spread: false };
}

// The job's waited total, shared with gh_budget_wait.sh. Missing is 0; unreadable is all of it.
function ledger(env, maxTotal) {
  const dir = path.join(env.RUNNER_TEMP || env.TMPDIR || '/tmp', 'gh-budget-wait');
  const file = path.join(dir, 'waited');
  return {
    spent() {
      let text;
      try {
        text = fs.readFileSync(file, 'utf8').trim();
      } catch (error) {
        return error.code === 'ENOENT' ? 0 : maxTotal;
      }
      return /^[0-9]+$/.test(text) ? Number(text) : maxTotal;
    },
    // Reserved before sleeping, as the shell wrapper does; false when it cannot be written.
    reserve(seconds, why) {
      try {
        fs.mkdirSync(dir, { recursive: true });
        const tmp = `${file}.${process.pid}`;
        fs.writeFileSync(tmp, String(this.spent() + seconds));
        fs.renameSync(tmp, file);
        fs.appendFileSync(path.join(dir, 'waits.log'), `${new Date().toISOString().slice(11, 19)}Z ${why}\n`);
        return true;
      } catch {
        return false;
      }
    },
  };
}

const PACE = { burstShare: 0.04, hour: 3600, jitter: 30, maxWait: 600 };

// Calls the hour may have used by `nowSeconds` (github_token_pace.py's allowed()).
function paceAllowed(pool, nowSeconds) {
  const opened = pool.reset - PACE.hour;
  const share = Math.max(0, Math.min(PACE.hour, nowSeconds - opened)) / PACE.hour;
  return Math.floor(pool.limit * (PACE.burstShare + (1 - PACE.burstShare) * share));
}

// Seconds until the pace line reaches `used`, never past the reset (github_token_pace.py's seconds_ahead()).
function paceSecondsAhead(pool, nowSeconds) {
  const calls = Math.max(0, pool.used - paceAllowed(pool, nowSeconds));
  if (!calls) return 0;
  const perMinute = pool.limit * (1 - PACE.burstShare) / 60;
  return Math.min(calls / perMinute * 60, Math.max(0, pool.reset - nowSeconds));
}

// The core pool as { limit, used, reset }, or null when it cannot be read. Sent on the client's own inner
// request (beneath this hook), so a refused read never waits on itself.
async function readCorePool(request, options) {
  try {
    const answer = await request({
      method: 'GET', url: '/rate_limit', baseUrl: options.baseUrl, headers: options.headers, request: options.request,
    });
    const core = answer && answer.data && answer.data.resources && answer.data.resources.core;
    if (!core || ![core.limit, core.used, core.reset].every(Number.isFinite) || core.limit <= 0) return null;
    return { limit: core.limit, used: core.used, reset: core.reset };
  } catch (_error) {
    return null;
  }
}

function install({ github, core, env = process.env, sleep, now, spare, random = Math.random, readPool = readCorePool } = {}) {
  if (!github || !github.hook) throw new Error('gh_budget_wait.cjs: install needs the github-script `github` client');
  const log = core || { notice: console.log, error: console.error };
  const pause = sleep || ((ms) => new Promise((resolve) => setTimeout(resolve, ms)));
  const clock = now || (() => Math.floor(Date.now() / 1000));
  const maxTotal = intEnv(env, 'GH_BUDGET_WAIT_MAX_SECONDS', 3600);
  const rateAttempts = intEnv(env, 'GH_BUDGET_WAIT_ATTEMPTS', 6);
  const serverAttempts = intEnv(env, 'GH_BUDGET_WAIT_5XX_ATTEMPTS', 4);
  // Waiters released at one reset wake over this many seconds, as gh_budget_wait.sh's do: on 2026-11-29
  // the hour from 03:55:26Z spent 2,659 calls in 5 minutes and was dry at 12.2 (run 46219794657).
  const spread = intEnv(env, 'GH_BUDGET_WAIT_SPREAD_SECONDS', 300);
  const book = ledger(env, maxTotal);

  // Sleep until the shared hour is on pace, at most PACE.maxWait s and what the job has left to wait.
  async function waitForPace(request, options) {
    const bound = Math.min(PACE.maxWait, maxTotal - book.spent());
    let waited = 0;
    let pool = bound > 0 ? await readPool(request, options) : null;
    while (pool) {
      const due = paceSecondsAhead(pool, clock());
      if (due <= 0 || waited >= bound) break;
      const step = Math.min(Math.ceil(due + random() * PACE.jitter), bound - waited);
      if (!book.reserve(step, `pace: ${pool.used} of ${pool.limit} used, ahead of pace; waiting ${step}s`)) break;
      await pause(step * 1000);
      waited += step;
      pool = await readPool(request, options);
    }
    if (!pool) return;
    const at = clock();
    const ahead = Math.max(0, pool.used - paceAllowed(pool, at));
    log.notice(`job-token-pace: gh-budget-wait-js at=${at} used=${pool.used} allowed=${paceAllowed(pool, at)} ahead=${ahead} waited=${waited}`);
  }

  github.hook.wrap('request', async (request, options) => {
    const what = `${options.method} ${options.url}`;
    let rateTries = 0;
    let serverTries = 0;
    let spareTried = !spare || options.method !== 'GET';
    for (;;) {
      try {
        return await request(options);
      } catch (error) {
        const kind = classify(error);
        if (!kind) throw error;
        let want;
        let note;
        if (kind === 'rate' && !spareTried) {
          spareTried = true;
          // Without `request`: it carries the first client's hook (and so its token); the spare adds its own.
          const { request: _ownHook, ...route } = options;
          try {
            const answer = await spare.request(route);
            log.notice(`GitHub API budget: ${what} was refused for the API rate limit; read it on the spare token instead of waiting`);
            return answer;
          } catch (spareError) {
            log.notice(`GitHub API budget: ${what} was refused for the API rate limit, and on the spare token too (${spareError.status || spareError.message})`);
          }
        }
        if (kind === 'rate') {
          rateTries += 1;
          note = `was refused for the API rate limit (try ${rateTries} of ${rateAttempts})`;
          if (rateTries >= rateAttempts) {
            log.error(`GitHub API: ${what} ${note}; failing: ${error.message}`);
            throw error;
          }
          const wait = rateLimitWait(error, rateTries, clock());
          const left = maxTotal - book.spent();
          if (wait.reset && wait.seconds > left) {
            log.error(`GitHub API: ${what} ${note}; the budget resets in ${wait.seconds}s, past this job's ${left}s left to wait (GH_BUDGET_WAIT_MAX_SECONDS=${maxTotal}); failing: ${error.message}`);
            throw error;
          }
          want = wait.spread ? wait.seconds + Math.floor(random() * (spread + 1)) : wait.seconds;
        } else {
          serverTries += 1;
          note = `got a GitHub server error ${error.status} (try ${serverTries} of ${serverAttempts})`;
          if (serverTries >= serverAttempts) {
            log.error(`GitHub API: ${what} ${note}; failing: ${error.message}`);
            throw error;
          }
          want = 10 * 2 ** (serverTries - 1);
        }
        const left = maxTotal - book.spent();
        if (left <= 0) {
          log.error(`GitHub API: ${what} ${note}; this job's ${maxTotal}s of waiting is spent; failing: ${error.message}`);
          throw error;
        }
        want = Math.min(want, left);
        const why = `${what} ${note}; waiting ${want}s`;
        if (!book.reserve(want, why)) {
          log.error(`GitHub API: ${what} ${note}; could not record a ${want}s wait; failing: ${error.message}`);
          throw error;
        }
        log.notice(`GitHub API budget: ${why}`);
        await pause(want * 1000);
        if (kind === 'rate') await waitForPace(request, options);
      }
    }
  });
  return github;
}

module.exports = { install, classify, rateLimitWait, paceAllowed, paceSecondsAhead };
