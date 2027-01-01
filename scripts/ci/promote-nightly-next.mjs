// Decide and perform a nightly-next promotion (cmuxterm-hq#2053).
//
// nightly.yml on main runs this from main's own checkout, never from the SHA
// under test, so the guard and .github/release-surface.txt are main's.
//
// decide() checks, in order:
//   G1  the SHA is on feat-cmux-next (not a fork-network or dropped commit);
//   G2  only with requireReleaseCompile (off by default since 2026-10-26): a
//       cmux-next.yml push run of this repository on feat-cmux-next for that
//       exact SHA has a successful "cmux-next Release compile (Xcode 26)" job;
//       the gate workflow is itself on the release surface. Off, the nightly
//       build of the promoted commit is the compile gate: nightly.yml compiles
//       the app itself and a failed compile publishes nothing, so the feed
//       keeps its last good build. Leo, 2026-10-26: "SKIP THE OLD FUCKING
//       NIGHTLY BUILDS THEN WE'RE JSUT BUILDING FROM THE TIP OR FUKCING / JUST
//       FUCKING USE MORE LINUX FIX THE FUCKING BUILDS". The cost: a tip that
//       does not compile is promoted and its nightly fails, where G2 refused it
//       up front;
//   G3  only with requireApproval (off by default since 2026-10-27): the
//       files changed from the current nightly-next to the SHA. If none
//       matches the release surface the promotion goes ahead ("promote");
//       otherwise it needs a release approver ("needs-ack");
//   G4  only with requireApproval: for "needs-ack", the landers of every
//       commit in the range (all parents, from the compare API) that touches
//       the surface: the push actor
//       (repository activity, compare before...after of each push), the
//       PR author and merger, and the commit author and committer. With the
//       policy line `@require_non_lander_approver on` the approval must come
//       from someone who is not a lander (ackDecision()); off, any approval in
//       the approval environment counts.
//   Approval is retired: nightly.yml's approval jobs never run and
//   promote-nightly-next moves a "needs-ack" decision like a "promote" one.
//   So without requireApproval, G3 and G4 are skipped ("skipped: no approval
//   needed"): G4 reads every commit of the range, and on a long range that
//   alone could run the 10-minute promote job out of time.
// A train commit (nightly-next-train.yml; docs/ci/nightly-next-train.md) is
// checked by G1'/G2' in place of G1/G2:
//   G1' its second parent is on feat-cmux-next, and its tree is that parent
//       with exactly its `Nightly-Train-Revert:` reverts, which the injected
//       verifyTrain() rebuilds (scripts/ci/nightly_next_train.py verify);
//   G2' a nightly-next-train.yml dispatch run of this repository on a
//       nightly-train/* ref for that exact SHA has a successful
//       "nightly-next train Release compile" job;
// and its first parent must be the current nightly-next. G3/G4 are unchanged.
//   G5  the cmux-tui tree of the SHA (of a train commit's second parent) is
//       published and daemon-tested: its tree-commit marker
//       (files.cmux.com/cmux-tui/tree-commits/<sha>.json, written by
//       cmux-tui-artifacts.yml on feat-cmux-next; contract in
//       scripts/cmux-next/tree-commit-marker.sh there) reads 200 and names the
//       SHA. A 404 refuses with the backfill command; any other answer is a
//       marker read failure, never "no tree". Nightly-next run 40445128409
//       failed when a direct promote moved nightly-next to 5d81874b while its
//       tree was still building. Main needs no tree key and no API call for it.
//       One exception, for a feat-cmux-next commit (not a train commit) whose
//       marker reads 404: when that commit's own nightly.yml carries the line
//       TREE_AT_INSTALL_LINE, its nightly builds the app at once, waits for
//       the commit's own attested tree before it installs the client, and
//       publishes only once the commit's marker exists (the same check, moved
//       into the run). Then the 404 does not refuse: the landing's build
//       starts while its tree compiles instead of after. The file is read
//       through the contents API at the SHA; a read failure, or a file without
//       the line (every commit before that nightly.yml), refuses as before.
// Anything it cannot establish is a "refuse" (fail closed).
//
// The functions take injected clients so tests drive them with a fake API.

export const SOURCE = 'feat-cmux-next';
export const TARGET = 'nightly-next';
export const GATE_WORKFLOW = '.github/workflows/cmux-next.yml';
// The exact Release compile jobs that gate a feat-cmux-next commit. The fleet job is what
// runs on feat-cmux-next pushes now; the Xcode 26 name is kept so a run from before the rename still counts.
// The 2026-12-06 rename to the fleet name stalled NIGHTLY silently: this list named only the old job.
export const GATE_JOBS = ['cmux-next fleet Release compile', 'cmux-next Release compile (Xcode 26)'];
export const GATE_JOB = GATE_JOBS[0];
export const ACK_ENVIRONMENT = 'release-surface-ack';
export const G3_G4_SKIPPED = 'skipped: no approval needed';
const BOT_LOGINS = new Set(['web-flow', 'github-actions[bot]', 'GitHub']);
const MAX_ACTIVITY_PAGES = 20;

// One installation's hourly core budget is shared by every job that mints its
// token. The promote job reads with the release App's own pool first and moves
// to a spare token (another App's pool) at once when a read is refused
// (budgetRequest). When the last token is refused too, wait briefly for the
// server's reset once per decision, without probing an empty bucket. A long
// reset is surfaced after three minutes instead of holding the promotion until
// a later hourly window. Never retry a write or a permission failure.
export const QUOTA_RESET_WAIT_MS = 3 * 60 * 1000;

// One bounded wait per hook for a spent pool's reset (x-ratelimit-reset),
// then one retry of `request`; otherwise `error` is thrown again.
function quotaResetWait({
  core, now = () => Date.now(), sleep = ms => new Promise(resolve => setTimeout(resolve, ms)), maxWaitMs = QUOTA_RESET_WAIT_MS,
} = {}) {
  let waited = false;
  return async (request, options, error) => {
    const headers = error.response?.headers || {};
    const reset = Number(headers['x-ratelimit-reset']);
    const delay = Math.max(1000, reset * 1000 - now() + 1000);
    if (waited || options.method !== 'GET' || error.status !== 403 ||
        String(headers['x-ratelimit-remaining']) !== '0' || !Number.isFinite(reset) || reset <= 0 ||
        delay > maxWaitMs) throw error;
    waited = true;
    core?.warning?.(`Installation quota exhausted on every read token; waiting ${Math.ceil(delay / 1000)}s until ${new Date(reset * 1000).toISOString()} before one read retry.`);
    await sleep(delay);
    return request(options);
  };
}

export function quotaResetRetry(options = {}) {
  const wait = quotaResetWait(options);
  return async (request, requestOptions) => {
    try {
      return await request(requestOptions);
    } catch (error) {
      return wait(request, requestOptions, error);
    }
  };
}

// Every token the promote job reads with, primary first: the release App's own
// installation pool (GH_TOKEN_PRIMARY), then the spares, each another pool
// (GH_TOKEN_SPARE: the cmux-bot App; GH_TOKEN_SPARE_ROUTE: the glaeda-route
// App; GH_TOKEN_FALLBACK: github.token, which every workflow in the repository
// shares). Empty (a failed mint) and repeated tokens are dropped. nightly.yml's
// `github-token:` is the same chain's head, so `github` is tokens[0]'s client.
export const READ_TOKEN_CHAIN = ['GH_TOKEN_PRIMARY', 'GH_TOKEN_SPARE', 'GH_TOKEN_SPARE_ROUTE', 'GH_TOKEN_FALLBACK'];
export function readTokens(env = {}) {
  return [...new Set(READ_TOKEN_CHAIN.map((name) => String(env[name] || '').trim()).filter(Boolean))];
}

// Why a token's request was refused, or null. 'rate limit': its installation
// pool (or GitHub's secondary limit) is spent, which another installation's
// token does not share. 'unreachable': a read this token's App may not make
// (the release App holds Contents and Workflows only; this repository is
// public, so most reads need no permission, and any it refuses go to the
// spare). A refused request did nothing on GitHub's side, so sending it again
// is safe.
export function refusal(error, options = {}) {
  const status = error?.status;
  const headers = error?.response?.headers || {};
  const message = `${error?.message || ''} ${error?.response?.data?.message || ''}`;
  if (status === 429) return 'rate limit';
  if (status === 403 && (String(headers['x-ratelimit-remaining']) === '0' || /rate limit|abuse detection/i.test(message))) {
    return 'rate limit';
  }
  if (status === 403 && (options.method || 'GET') === 'GET' && /not accessible by integration/i.test(message)) {
    return 'unreachable';
  }
  return null;
}

// A GET whose answer cannot change while one decision is made: refs, compares,
// commits, trees, contents at a commit, a commit's pull requests, annotations.
// Never an /actions/ read (admittedTrain polls those until a run shows up).
const UNKEYED = new Set(['method', 'url', 'baseUrl', 'headers', 'request', 'mediaType']);
function memoKey(options) {
  if ((options.method || 'GET') !== 'GET' || /\/actions\/|\/rate_limit/.test(String(options.url))) return null;
  const params = Object.keys(options).filter((key) => !UNKEYED.has(key)).sort().map((key) => [key, options[key]]);
  return JSON.stringify([options.url, options.mediaType?.format || '', params]);
}

// The hook's options carry its own client's request hook (Octokit's
// request.hook) and may carry an authorization header: a spare's client gets
// neither, so the call goes out through the spare's own auth.
function forward(client, options) {
  const { request: { hook, ...request } = {}, headers: { authorization, ...headers } = {}, ...rest } = options;
  return client.request({ ...rest, headers, request });
}

// The promote job's request hook (github.hook.wrap('request', ...)), so no read
// runs on one token alone (cmux#44171's gh_budget_wait.sh GH_TOKEN_SPARE, for
// Octokit). The first refusal for the rate limit (or a read the token cannot
// make) sends the call again at once on the next spare's client, which then
// takes every later call (a spent pool stays spent until its reset). When the
// last token is refused too, one bounded wait (quotaResetWait) applies.
// `memo` answers a repeated snapshot GET (memoKey) from the first answer:
// decideNewest decides each candidate through decide(), whose ranges overlap,
// and every decide() read the same refs, compares and commits again. A failed
// read is not kept, so retrying() still sends it again.
export function budgetRequest({ core, spares = [], memo = true, now, sleep, maxWaitMs } = {}) {
  const wait = quotaResetWait({ core, now, sleep, maxWaitMs });
  let active = 0; // 0: the hook's own client (the primary token); n: spares[n - 1]
  const cache = new Map();
  const send = async (request, options) => {
    for (;;) {
      const at = active;
      const go = at === 0 ? request : (o) => forward(spares[at - 1], o);
      try {
        return await go(options);
      } catch (error) {
        const why = refusal(error, options);
        if (!why) throw error;
        if (at < spares.length) {
          if (active === at) {
            active = at + 1;
            core?.notice?.(`${options.method || 'GET'} ${options.url} was refused on read token ${at + 1} of ${spares.length + 1} (${why}); it and every later call go out on token ${at + 2} now.`);
          }
          continue;
        }
        if (why !== 'rate limit' || options.request?.skipQuotaWait) throw error;
        return wait(go, options, error);
      }
    }
  };
  return async (request, options) => {
    const key = memo ? memoKey(options) : null;
    if (!key) return send(request, options);
    if (!cache.has(key)) {
      const pending = send(request, options);
      cache.set(key, pending);
      pending.catch(() => {
        if (cache.get(key) === pending) cache.delete(key);
      });
    }
    return cache.get(key);
  };
}

export function parseSurface(text) {
  return text
    .split('\n')
    .map((line) => line.trim())
    .filter((line) => line && !line.startsWith('#') && !line.startsWith('@'));
}

// Policy lines in the surface file: `@<name> on|off`. Read from main.
// require_non_lander_approver (default off): when on, the approval must come
// from someone who did not land the range and did not start the run. When
// off, any approval in the environment counts (the environment's reviewers
// still decide who can approve).
export function parsePolicy(text) {
  const policy = { require_non_lander_approver: false };
  for (const raw of text.split('\n')) {
    const line = raw.trim();
    if (!line.startsWith('@')) continue;
    const match = /^@([a-z_]+)\s+(on|off)$/.exec(line);
    // A typo must not silently leave a rule off: an unknown policy line throws.
    if (!match || !(match[1] in policy)) throw new Error(`unknown policy line in the release surface: ${line}`);
    policy[match[1]] = match[2] === 'on';
  }
  return policy;
}

function globToRegExp(glob) {
  let pattern = '';
  for (let i = 0; i < glob.length; i += 1) {
    const char = glob[i];
    if (char === '*' && glob[i + 1] === '*') {
      pattern += '.*';
      i += 1;
      if (glob[i + 1] === '/') i += 1;
    } else if (char === '*') {
      pattern += '[^/]*';
    } else if (char === '?') {
      pattern += '[^/]';
    } else {
      pattern += char.replace(/[.+^${}()|[\]\\]/g, '\\$&');
    }
  }
  return new RegExp(`^${pattern}$`);
}

export function surfaceMatcher(globs) {
  const patterns = globs.map(globToRegExp);
  return (path) => patterns.some((pattern) => pattern.test(path));
}

const refuse = (reason, extra = {}) => ({ action: 'refuse', reason, ...extra });

// G5: the tree-commit marker (feat-cmux-next's scripts/cmux-next/tree-commit-marker.sh).
export const TREE_MARKER_BASE = 'https://files.cmux.com/cmux-tui/tree-commits';
export const TREE_BACKFILL = 'gh workflow run cmux-tui-artifacts.yml -R manaflow-ai/cmux --ref feat-cmux-next';
export const TREE_REQUEST_AGAIN = 'gh workflow run nightly-next-tick.yml -R manaflow-ai/cmux --ref main';

// Reads one marker: { url, status, body } or { url, status, error }. The query
// string bypasses a cached 404 at the CDN edge. Status 0 is no complete
// response. Redirects are not followed (a 3xx is a read failure, as in the
// shell check), and a 404 counts only once its body has been read in full.
export async function fetchTreeMarker(sha, { fetchImpl = globalThis.fetch, now = () => Date.now(), timeoutMs = 30_000 } = {}) {
  const url = `${TREE_MARKER_BASE}/${sha}.json`;
  let response;
  try {
    response = await fetchImpl(`${url}?t=${now()}`, { signal: AbortSignal.timeout(timeoutMs), redirect: 'manual' });
  } catch (error) {
    return { url, status: 0, error: error.message };
  }
  if (response.status === 404) {
    try {
      await response.text();
    } catch (error) {
      return { url, status: 0, error: `the 404 was cut off (${error.message})` };
    }
    return { url, status: 404 };
  }
  if (response.status !== 200) return { url, status: response.status };
  try {
    return { url, status: 200, body: await response.json() };
  } catch (error) {
    return { url, status: 200, error: `the body does not parse (${error.message})` };
  }
}

// The line (trimmed, whole) in a commit's .github/workflows/nightly.yml that
// says its nightly waits for its own tree at install and gates publication on
// the commit's tree-commit marker (feat-cmux-next's nightly.yml, top-level env).
export const TREE_AT_INSTALL_LINE = 'NIGHTLY_NEXT_TREE_AT_INSTALL: v1';
export const NIGHTLY_WORKFLOW_PATH = '.github/workflows/nightly.yml';

// G7: the golden Release compile (nightly-golden-compile.yml on feat-cmux-next, scripts/ci/nightly_golden.py)
// sets this status on each commit it compiled and moves refs/golden/compile forward on success.
// Only a red verdict holds a commit back; one still compiling or never compiled is promoted (RFD 0217).
// The tick (request-nightly-next.sh golden_compiled) already took only a golden commit, but a dispatch
// to this guard did not check: on 2026-12-06 a manual promote of 51c9810f38 (run 47629864068),
// a commit with no golden status, shipped the Release compile break of 569eca77 (#74919).
export const GOLDEN_STATUS = 'nightly-golden/compile';
export const GOLDEN_REF = 'golden/compile';

// { ref(): the refs/golden/compile commit or null when the ref does not exist (no golden gate yet),
//   state(sha): the latest GOLDEN_STATUS state of sha or null }. Both throw on a failed read.
export function goldenReader(github, owner, repo) {
  return {
    ref: async () => {
      try {
        return (await github.rest.git.getRef({ owner, repo, ref: GOLDEN_REF })).data.object.sha;
      } catch (error) {
        if (error.status === 404) return null;
        throw error;
      }
    },
    state: async (sha) => {
      const { data } = await github.rest.repos.listCommitStatusesForRef({ owner, repo, ref: sha, per_page: 100 });
      return (data || []).find((status) => status.context === GOLDEN_STATUS)?.state || null;
    },
  };
}

// Reads <sha>'s nightly.yml: its text, or throws.
export function workflowReader(github, owner, repo) {
  return async (sha) => {
    const { data } = await github.rest.repos.getContent({
      owner, repo, path: NIGHTLY_WORKFLOW_PATH, ref: sha, mediaType: { format: 'raw' },
    });
    if (typeof data !== 'string') throw new Error(`${NIGHTLY_WORKFLOW_PATH} at ${sha} is not a file`);
    return data;
  };
}

// GitHub refuses to parse a workflow file over this many bytes.
export const WORKFLOW_BYTE_LIMIT = 512_000;

// Calls read(key) once per key; later calls share its promise.
function onceEach(read) {
  const seen = new Map();
  return (key) => {
    if (!seen.has(key)) seen.set(key, read(key));
    return seen.get(key);
  };
}

// The UTF-8 byte size of <sha>'s nightly.yml, or null when it cannot be read.
export async function nightlyWorkflowBytes(readWorkflow, sha) {
  try {
    return Buffer.byteLength(String(await readWorkflow(sha)), 'utf8');
  } catch {
    return null;
  }
}

// true when <sha>'s nightly.yml has TREE_AT_INSTALL_LINE, false when it
// does not, and { error } when it cannot be read.
export async function waitsForTreeAtInstall(readWorkflow, sha) {
  let text;
  try {
    text = await readWorkflow(sha);
  } catch (error) {
    return { error: `${NIGHTLY_WORKFLOW_PATH} at ${sha} could not be read (${error.status || error.message})` };
  }
  return String(text).split('\n').some((line) => line.trim() === TREE_AT_INSTALL_LINE);
}

// null when the marker says the tree of `sha` is ready, else the refusal reason.
export async function treeMarkerGate(readTreeMarker, sha) {
  return (await treeMarkerCheck(readTreeMarker, sha)).reason;
}

// { reason: null } when ready; else { reason, missing }, where missing is true
// only for a clean 404 (never a read failure or a malformed marker).
export async function treeMarkerCheck(readTreeMarker, sha) {
  let marker;
  try {
    marker = await readTreeMarker(sha);
  } catch (error) {
    marker = { status: 0, error: error.message };
  }
  const url = marker?.url || `${TREE_MARKER_BASE}/${sha}.json`;
  if (marker?.status === 404 && !marker.error) {
    return { missing: true, reason: `${sha} has no cmux-tui tree-commit marker (${url}): its tree is not published and daemon-tested yet, or the marker was never written; nothing promoted. Backfill: ${TREE_BACKFILL} (marks every recent feat-cmux-next commit whose tree is ready), then request again: ${TREE_REQUEST_AGAIN}` };
  }
  if (marker?.status !== 200 || marker.error) {
    return { missing: false, reason: `tree marker read failed for ${sha} (${url}: ${marker?.error || `HTTP ${marker?.status}`}); nothing promoted. A read failure, not a missing tree: request again once files.cmux.com answers (${TREE_REQUEST_AGAIN})` };
  }
  const body = marker.body;
  const hex40 = (v) => typeof v === 'string' && /^[0-9a-f]{40}$/.test(v);
  if (body?.commit !== sha || !hex40(body?.key) || !hex40(body?.publishedBy)
      || typeof body?.markedBy !== 'string' || !body.markedBy.trim()) {
    return { missing: false, reason: `tree marker read failed for ${sha} (${url}): it is not a complete marker of ${sha} (commit ${body?.commit || 'none'}, key ${body?.key || 'none'}, publishedBy ${body?.publishedBy || 'none'}, markedBy ${body?.markedBy ? 'set' : 'none'}); nothing promoted` };
  }
  return { reason: null };
}

async function admitted(github, owner, repo, sha, { attempts, delayMs, sleep, core }) {
  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    const runs = await github.paginate(github.rest.actions.listWorkflowRuns, {
      owner, repo, workflow_id: 'cmux-next.yml', event: 'push', branch: SOURCE, head_sha: sha, per_page: 100,
    });
    for (const run of runs) {
      if (run.head_sha !== sha || run.head_branch !== SOURCE || run.event !== 'push') continue;
      if (run.path !== GATE_WORKFLOW) continue;
      if (run.head_repository?.full_name !== `${owner}/${repo}`) continue;
      const jobs = await github.paginate(github.rest.actions.listJobsForWorkflowRun, {
        owner, repo, run_id: run.id, filter: 'latest', per_page: 100,
      });
      if (jobs.some((job) => job.status === 'completed' && GATE_JOBS.includes(job.name) && job.conclusion === 'success')) {
        return true;
      }
    }
    if (attempt < attempts) {
      core?.notice?.(`The exact ${GATE_JOB} result is not visible yet; retrying promotion admission (${attempt}/${attempts - 1}).`);
      await sleep(delayMs);
    }
  }
  return false;
}

// A tip can still be compiling while an older commit has already finished its
// exact Release compile. Keep the safety gate, but promote the newest green
// source commit instead of waiting for the tip. This scan is bounded by the
// workflow-run API page and only accepts same-repository push runs on the
// source branch with the exact gate job green.
async function newestGreenSourceCommit(github, owner, repo, targetSha, excludeSha) {
  const runs = await github.paginate(github.rest.actions.listWorkflowRuns, {
    owner, repo, workflow_id: 'cmux-next.yml', event: 'push', branch: SOURCE, per_page: 100,
  });
  const ordered = [...runs].sort((a, b) => Date.parse(b.created_at || 0) - Date.parse(a.created_at || 0) || Number(b.id) - Number(a.id));
  const green = [];
  // Loud failure: a completed gate run whose jobs match no GATE_JOBS name means the gate was renamed.
  // Skipping silently is what stalled NIGHTLY on 2026-12-06, so this throws (the promote job goes red).
  const unmatched = [];
  for (const run of ordered) {
    const candidate = run.head_sha;
    if (!candidate || candidate === excludeSha || run.event !== 'push' || run.head_branch !== SOURCE ||
        run.path !== GATE_WORKFLOW || run.head_repository?.full_name !== `${owner}/${repo}`) continue;
    let lineage;
    try {
      lineage = (await github.rest.repos.compareCommitsWithBasehead({
        owner, repo, basehead: `${candidate}...${targetSha}`,
      })).data.status;
    } catch {
      continue;
    }
    if (lineage !== 'ahead' && lineage !== 'identical') continue;
    const jobs = await github.paginate(github.rest.actions.listJobsForWorkflowRun, {
      owner, repo, run_id: run.id, filter: 'latest', per_page: 100,
    });
    if (jobs.some((job) => job.status === 'completed' && GATE_JOBS.includes(job.name) && job.conclusion === 'success')) green.push(candidate);
    else if (run.status === 'completed' && run.conclusion === 'success' && jobs.length > 0 && !jobs.some((job) => GATE_JOBS.includes(job.name))) {
      unmatched.push(...jobs.map((job) => job.name));
    }
  }
  if (green.length === 0 && unmatched.length > 0) {
    throw new Error(`GATE JOB NAME MISMATCH: no job in ${GATE_WORKFLOW} matches any of GATE_JOBS ${JSON.stringify(GATE_JOBS)}; the gate run jobs were ${JSON.stringify([...new Set(unmatched)])}. Update GATE_JOBS in scripts/ci/promote-nightly-next.mjs.`);
  }
  if (green.length === 0) return null;
  // Run creation time is not commit order: reruns and delayed workflow runs
  // can make an older commit appear newer. Prefer the candidate that is a
  // descendant of every other green candidate; keep the first candidate only
  // when GitHub cannot relate two merge-shaped histories.
  let newest = green[0];
  for (const candidate of green.slice(1)) {
    try {
      const relation = (await github.rest.repos.compareCommitsWithBasehead({
        owner, repo, basehead: `${newest}...${candidate}`,
      })).data.status;
      if (relation === 'ahead') newest = candidate;
    } catch {
      // The candidate was already proven on the source branch; leave the
      // deterministic run-order winner when the pairwise comparison fails.
    }
  }
  return newest;
}

// A train commit (scripts/ci/nightly_next_train.py): two parents, the
// nightly-next head it was made on and a feat-cmux-next tip, and the
// `Nightly-Train: v1` trailer. Anything else (or an unreadable commit) is not a
// train commit and goes through G1/G2, which refuse what they cannot place.
export const TRAIN_TRAILER = 'Nightly-Train: v1';
export const TRAIN_WORKFLOW = '.github/workflows/nightly-next-train.yml';
export const TRAIN_GATE_JOB = 'nightly-next train Release compile';
export const TRAIN_REF_PREFIX = 'nightly-train/';

export async function readTrainCommit(github, owner, repo, sha) {
  let data;
  try {
    ({ data } = await github.rest.git.getCommit({ owner, repo, commit_sha: sha }));
  } catch {
    return null;
  }
  const lines = String(data?.message || '').split('\n').map((line) => line.trim());
  if (!lines.includes(TRAIN_TRAILER) || (data.parents || []).length !== 2) return null;
  return { firstParent: data.parents[0].sha, tip: data.parents[1].sha };
}

// verifyTrain for decide(): run the train script's `verify --fetch` in the
// guard's checkout (main's copy of the script) and read its JSON verdict.
export function trainVerifier(script, { cwd = process.cwd(), spawn } = {}) {
  return async (sha) => {
    const run = spawn || (await import('node:child_process')).spawnSync;
    const proc = run('python3', [script, 'verify', '--fetch', '--commit', sha], { cwd, encoding: 'utf8', timeout: 600000 });
    let verdict = null;
    try {
      verdict = JSON.parse(String(proc.stdout || '').trim().split('\n').pop());
    } catch {
      verdict = null;
    }
    if (!verdict || typeof verdict.ok !== 'boolean') {
      throw new Error(`verify exited ${proc.status}: ${String(proc.stderr || '').trim().slice(0, 400)}`);
    }
    return { ok: verdict.ok && proc.status === 0, reason: verdict.reason };
  };
}

async function admittedTrain(github, owner, repo, sha, { attempts, delayMs, sleep, core }) {
  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    const runs = await github.paginate(github.rest.actions.listWorkflowRuns, {
      owner, repo, workflow_id: 'nightly-next-train.yml', event: 'workflow_dispatch', head_sha: sha, per_page: 100,
    });
    for (const run of runs) {
      if (run.head_sha !== sha || run.event !== 'workflow_dispatch') continue;
      if (run.path !== TRAIN_WORKFLOW || !String(run.head_branch || '').startsWith(TRAIN_REF_PREFIX)) continue;
      if (run.head_repository?.full_name !== `${owner}/${repo}`) continue;
      const jobs = await github.paginate(github.rest.actions.listJobsForWorkflowRun, {
        owner, repo, run_id: run.id, filter: 'latest', per_page: 100,
      });
      if (jobs.some((job) => job.status === 'completed' && job.name === TRAIN_GATE_JOB && job.conclusion === 'success')) {
        return true;
      }
    }
    if (attempt < attempts) {
      core?.notice?.(`The ${TRAIN_GATE_JOB} result of ${sha} is not visible yet; retrying (${attempt}/${attempts - 1}).`);
      await sleep(delayMs);
    }
  }
  return false;
}

// The compare API returns at most this many commits per page and files only on
// its first page (at most 300). It pages through ranges of any length, so the
// guard reads every page; anything it cannot list in full is refused.
const COMPARE_PAGE = 100;
// A budget, not a history limit: G4 reads each commit of the range once, and
// the job token allows 15,000 requests an hour. A range over this budget is
// refused (fail closed) instead of running the token dry halfway through.
// It was 1000 until 2026-10-20, when a 1782-commit range (1549 of them from
// one merge) had no smaller step and blocked every nightly (run 39407965731).
const MAX_RANGE_COMMITS = 10000;
const COMMIT_FILE_CAP = 3000;
// Per-commit reads in flight at once. One by one, a 1782-commit range ran the
// decide job past its 10-minute limit (run 39410930509); 16 stays well under
// GitHub's secondary rate limit for concurrent requests.
const READ_CONCURRENCY = 16;

// GitHub answers a read with a 5xx now and then (run 39413299148). A read
// that fails that way is tried again after a short wait, up to this many
// times in all; a 4xx or a lasting 5xx still throws (fail closed).
const READ_ATTEMPTS = 4;

async function retrying(fn, sleep) {
  for (let attempt = 1; ; attempt += 1) {
    try {
      return await fn();
    } catch (error) {
      if (!(error?.status >= 500) || attempt >= READ_ATTEMPTS) throw error;
      await sleep(1000 * 2 ** attempt);
    }
  }
}

// fn over items with at most `limit` calls in flight; results in input order.
async function mapLimit(items, limit, fn) {
  const results = new Array(items.length);
  let next = 0;
  const worker = async () => {
    while (next < items.length) {
      const index = next;
      next += 1;
      results[index] = await fn(items[index], index);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return results;
}

// One compare request, memoized for the life of a decision: the guard reads
// the same range several times and the job token's quota is shared.
function comparer(github, owner, repo) {
  const cache = new Map();
  return async (basehead, page = 1, perPage = COMPARE_PAGE) => {
    const key = `${basehead}#${page}#${perPage}`;
    if (!cache.has(key)) {
      cache.set(key, github.rest.repos.compareCommitsWithBasehead({ owner, repo, basehead, per_page: perPage, page }).then((r) => r.data));
    }
    return cache.get(key);
  };
}

// Every commit in base...head (all parents, merges included), from the compare
// API's paginated commit list. Returns null when the list cannot be read in full.
async function rangeCommits(compare, base, head) {
  const first = await compare(`${base}...${head}`, 1);
  const total = first.total_commits;
  if (typeof total !== 'number' || total > MAX_RANGE_COMMITS) return null;
  // Page count from the first page's total; every page is read, and the
  // pages must add up to exactly that many distinct commits.
  const pages = Math.max(1, Math.ceil(total / COMPARE_PAGE));
  const commits = [...(first.commits || [])];
  for (let page = 2; page <= pages; page += 1) {
    const data = await compare(`${base}...${head}`, page);
    if (data.total_commits !== total) return null;
    const batch = data.commits || [];
    if (batch.length === 0) break;
    commits.push(...batch);
  }
  if (commits.length !== total || new Set(commits.map((commit) => commit.sha)).size !== total) return null;
  return commits;
}

// The release surface blobs of a commit: path -> blob SHA for every path that
// matches the surface, read from the git trees of the surface's directories
// (an exact content view, no diff API). Returns null when a tree is truncated.
function surfaceDirectories(globs) {
  const dirs = new Set();
  for (const glob of globs) {
    const wildcard = glob.search(/[*?]/);
    const literal = wildcard === -1 ? glob : glob.slice(0, wildcard);
    const dir = literal.includes('/') ? literal.slice(0, literal.lastIndexOf('/')) : '';
    dirs.add(dir);
  }
  const sorted = [...dirs].sort((x, y) => x.length - y.length);
  return sorted.filter((dir, index) => !sorted.slice(0, index).some((parent) => parent === '' || dir.startsWith(`${parent}/`)));
}

async function surfaceBlobs(github, owner, repo, commitSha, dirs, matches) {
  const { data: commit } = await github.rest.git.getCommit({ owner, repo, commit_sha: commitSha });
  const blobs = new Map();
  for (const dir of dirs) {
    let tree = commit.tree.sha;
    let found = true;
    for (const part of dir ? dir.split('/') : []) {
      const { data } = await github.rest.git.getTree({ owner, repo, tree_sha: tree });
      if (data.truncated) return null;
      const entry = (data.tree || []).find((item) => item.path === part && item.type === 'tree');
      if (!entry) { found = false; break; }
      tree = entry.sha;
    }
    if (!found) continue;
    const { data } = await github.rest.git.getTree({ owner, repo, tree_sha: tree, recursive: 'true' });
    if (data.truncated) return null;
    for (const item of data.tree || []) {
      if (item.type !== 'blob' && item.type !== 'commit') continue;
      const path = dir ? `${dir}/${item.path}` : item.path;
      if (matches(path)) blobs.set(path, `${item.mode}:${item.sha}`);
    }
  }
  return blobs;
}

// One commit with its full file list. Returns null when GitHub truncates it.
async function commitWithFiles(github, owner, repo, sha) {
  const { data } = await github.rest.repos.getCommit({ owner, repo, ref: sha, per_page: 100, page: 1 });
  let files = data.files || [];
  let last = files.length;
  for (let page = 2; last >= 100 && page <= COMMIT_FILE_CAP / 100 + 1; page += 1) {
    const { data: more } = await github.rest.repos.getCommit({ owner, repo, ref: sha, per_page: 100, page });
    last = (more.files || []).length;
    files = files.concat(more.files || []);
  }
  if (files.length >= COMMIT_FILE_CAP) return null;
  return { ...data, files };
}

// Map each commit to every actor whose push brought it: the commits a push
// brought are compare(before...after). The activity API pages with a cursor.
async function pushActors(github, owner, repo, compare, wanted, rangeSet, boundary) {
  const actors = new Map([...wanted].map((sha) => [sha, new Set()]));
  const unresolved = () => [...wanted].some((sha) => actors.get(sha).size === 0);
  let reachedBoundary = !boundary;
  let pages = 0;
  for await (const response of github.paginate.iterator('GET /repos/{owner}/{repo}/activity', {
    owner, repo, ref: `refs/heads/${SOURCE}`, per_page: 100,
  })) {
    pages += 1;
    for (const event of response.data || []) {
      if (boundary && event.before === boundary) reachedBoundary = true;
      if (!rangeSet.has(event.after)) continue;
      if (!unresolved() && reachedBoundary) continue;
      // A branch creation (before = zeros) credits only its tip; the other
      // commits stay unresolved, which the caller treats as unknown.
      let brought = [event.after];
      if (!/^0+$/.test(event.before || '')) {
        let range = null;
        try { range = await rangeCommits(compare, event.before, event.after); } catch { range = null; }
        if (!range) {
          // This push's commits cannot be listed: its actor is unknown for
          // every wanted commit, so no lander can drop out of the list.
          for (const sha of wanted) actors.get(sha).add('');
          continue;
        }
        brought = brought.concat(range.map((commit) => commit.sha));
      }
      for (const sha of brought) {
        if (actors.has(sha)) actors.get(sha).add(event.actor?.login || '');
      }
    }
    if ((!unresolved() && reachedBoundary) || pages >= MAX_ACTIVITY_PAGES) break;
  }
  return actors;
}

async function landersOf(github, owner, repo, commit, actors) {
  const logins = new Set();
  const add = (login) => { if (login && !BOT_LOGINS.has(login)) logins.add(login); };
  // GitHub leaves these users null when an email is not linked to an account.
  // Silently omitting that identity would let a release approver approve their
  // own commit while the non-lander policy appears to be enabled.
  if (!commit.author?.login || !commit.committer?.login) return null;
  add(commit.author?.login);
  add(commit.committer?.login);
  const pushers = actors.get(commit.sha);
  if (!pushers || pushers.size === 0 || pushers.has('')) return null;
  pushers.forEach(add);
  const { data: pulls } = await github.request('GET /repos/{owner}/{repo}/commits/{commit_sha}/pulls', {
    owner, repo, commit_sha: commit.sha,
  });
  for (const pull of pulls || []) {
    if (!pull.merged_at) continue;
    if (!pull.user?.login) return null;
    add(pull.user?.login);
    const { data: full } = await github.rest.pulls.get({ owner, repo, pull_number: pull.number });
    if (!full.merged_by?.login) return null;
    add(full.merged_by?.login);
    // Anyone whose commits are in the merged PR counts as a lander too.
    const prCommits = await github.paginate(github.rest.pulls.listCommits, { owner, repo, pull_number: pull.number, per_page: 100 });
    for (const prCommit of prCommits) {
      if (!prCommit.author?.login || !prCommit.committer?.login) return null;
      add(prCommit.author?.login);
      add(prCommit.committer?.login);
    }
  }
  return logins;
}

export async function decide({
  github, owner, repo, sha, surfaceText, core, sleep = (ms) => new Promise((r) => setTimeout(r, ms)),
  debounce = false, minIntervalHours = 0, admissionAttempts = 6, admissionDelayMs = 5000, now = () => Date.now(),
  verifyTrain = null, requireReleaseCompile = false, requireApproval = false, readTreeMarker = fetchTreeMarker,
  readWorkflow = null, readGolden = null,
}) {
  if (!/^[0-9a-f]{40}$/.test(sha)) return refuse(`promote_nightly_next_sha must be 40 lowercase hex characters, got ${sha}`);

  const sourceHead = (await github.rest.git.getRef({ owner, repo, ref: `heads/${SOURCE}` })).data.object.sha;
  const onSourceStatus = async (commit) => {
    try {
      return (await github.rest.repos.compareCommitsWithBasehead({ owner, repo, basehead: `${commit}...${sourceHead}` })).data.status;
    } catch (error) {
      return { error: `${commit} cannot be compared with ${SOURCE} (${error.status || error.message})` };
    }
  };
  const train = await readTrainCommit(github, owner, repo, sha);
  let trainFirstParent = null;
  if (train) {
    // G1' (docs/ci/nightly-next-train.md): the second parent is on
    // feat-cmux-next and the tree is that parent with exactly the listed
    // reverts, which the verifier rebuilds itself (it trusts no list).
    const status = await onSourceStatus(train.tip);
    if (status?.error) return refuse(status.error);
    if (status !== 'ahead' && status !== 'identical') {
      return refuse(`train commit ${sha}: its second parent ${train.tip} is not on ${SOURCE} (compare status ${status})`);
    }
    if (typeof verifyTrain !== 'function') return refuse(`train commit ${sha}: no train tree verifier in this job; nothing promoted`);
    let verdict;
    try {
      verdict = await verifyTrain(sha);
    } catch (error) {
      return refuse(`train commit ${sha}: the tree check failed to run (${error.message})`);
    }
    if (!verdict?.ok) return refuse(`train commit ${sha}: ${verdict?.reason || 'its tree is not its second parent minus its listed reverts'}`);
    // G2': a green Release compile of this exact commit in nightly-next-train.yml.
    if (!(await admittedTrain(github, owner, repo, sha, { attempts: admissionAttempts, delayMs: admissionDelayMs, sleep, core }))) {
      return refuse(`train commit ${sha} has no ${TRAIN_WORKFLOW} dispatch run on a ${TRAIN_REF_PREFIX}* ref in ${owner}/${repo} with a successful "${TRAIN_GATE_JOB}" job`);
    }
    trainFirstParent = train.firstParent;
  } else {
    // G1: on feat-cmux-next.
    const onSource = await onSourceStatus(sha);
    if (onSource?.error) return refuse(onSource.error);
    if (onSource !== 'ahead' && onSource !== 'identical') {
      return refuse(`${sha} is not on ${SOURCE} (compare status ${onSource})`);
    }

    // G2 (requireReleaseCompile only): the trusted gate. If the requested tip
    // is still compiling, use the newest earlier source commit whose exact
    // Release compile is already green. Off, the tip goes to its own nightly
    // build, which compiles it and publishes nothing when that fails.
    if (requireReleaseCompile && !(await admitted(github, owner, repo, sha, { attempts: admissionAttempts, delayMs: admissionDelayMs, sleep, core }))) {
      const fallback = await newestGreenSourceCommit(github, owner, repo, sha, sha);
      if (!fallback) {
        return refuse(`${sha} has no ${GATE_WORKFLOW} push run on ${SOURCE} in ${owner}/${repo} with a successful "${GATE_JOB}" job, and no earlier green source commit was found`);
      }
      core?.notice?.(`The requested tip ${sha} is not Release-green; promoting the newest green source commit ${fallback}.`);
      sha = fallback;
      if (!(await admitted(github, owner, repo, sha, { attempts: 1, delayMs: 0, sleep, core }))) {
        return refuse(`${sha} lost its successful "${GATE_JOB}" result while promotion was being decided`);
      }
    }

    // G7: a green golden Release compile of this exact commit, or else refs/golden/compile when it is an
    // ancestor of the request (the newest commit known to compile). A missing refs/golden/compile refuses:
    // a commit with no golden pass never promotes (569eca77 shipped that way).
    const golden = readGolden || goldenReader(github, owner, repo);
    let goldenHead;
    try {
      goldenHead = await golden.ref();
    } catch (error) {
      return refuse(`refs/${GOLDEN_REF} cannot be read (${error.status || error.message}); nothing promoted`);
    }
    if (!goldenHead) {
      return refuse(`refs/${GOLDEN_REF} does not exist, so no commit has a recorded ${GOLDEN_STATUS} pass; nothing promoted`);
    }
    if (goldenHead !== sha) {
      let state;
      try {
        state = await golden.state(sha);
      } catch (error) {
        return refuse(`the ${GOLDEN_STATUS} status of ${sha} cannot be read (${error.status || error.message}); nothing promoted`);
      }
      // RFD 0217 (one build per commit; Leo, 2026-12-08: "is anything building?"): a commit whose golden compile
      // has not finished (pending, or never ran because a newer push superseded it) is promoted itself, at once.
      // Its nightly's own Release compile is its compile check, and a red one publishes nothing. Waiting cost a
      // Mac queue plus a second 10-18 min compile of the same commit before every NIGHTLY. Only a red golden
      // verdict (failure, error) still falls back to refs/golden/compile.
      if (state !== 'success' && state !== 'failure' && state !== 'error') {
        core?.notice?.(`${sha} has no ${GOLDEN_STATUS} verdict yet (${state || 'none'}); promoting it without waiting: its nightly's own Release compile is the compile check and a red one publishes nothing.`);
      } else if (state !== 'success') {
        let relation;
        try {
          relation = (await github.rest.repos.compareCommitsWithBasehead({ owner, repo, basehead: `${goldenHead}...${sha}` })).data.status;
        } catch (error) {
          return refuse(`${sha} has no green ${GOLDEN_STATUS} and refs/${GOLDEN_REF} (${goldenHead}) cannot be compared with it (${error.status || error.message})`);
        }
        if (relation !== 'ahead') {
          return refuse(`${sha} has no green ${GOLDEN_STATUS} (${state || 'none'}) and refs/${GOLDEN_REF} (${goldenHead}) is not its ancestor (compare status ${relation}); nothing promoted`);
        }
        core?.notice?.(`${sha} has no green ${GOLDEN_STATUS} (${state || 'none'}); promoting refs/${GOLDEN_REF} ${goldenHead}, the newest commit known to compile.`);
        sha = goldenHead;
      }
    }
  }

  // G6: GitHub will start its nightly. GitHub does not parse a workflow file
  // over WORKFLOW_BYTE_LIMIT: the push records a run named after the file's
  // path that fails with no jobs, and nightly-next sits on a commit that never
  // builds. 2026-11-26: 711b39cb7 (18:25Z) and a94af7249 had a 512,450-byte
  // nightly.yml (two PRs each under the limit merged over it); this guard
  // reported "Promoted ... its push run publishes it" and nothing published
  // for five hours. An unreadable file promotes as before (G5 decides).
  // One read per commit serves G6 and G5.
  const readOnce = onceEach(readWorkflow || workflowReader(github, owner, repo));
  const workflowSize = await nightlyWorkflowBytes(readOnce, sha);
  if (workflowSize > WORKFLOW_BYTE_LIMIT) {
    return refuse(`${NIGHTLY_WORKFLOW_PATH} at ${sha} is ${workflowSize} bytes, over GitHub's ${WORKFLOW_BYTE_LIMIT}-byte workflow limit: GitHub would not start its nightly, so ${TARGET} stays where it is; bring the file under the limit on ${SOURCE}`);
  }

  // G5: the tree is published and daemon-tested. A train commit carries its
  // second parent's tree minus its listed reverts; the parent's marker stands
  // for it (the train is off unless vars.NIGHTLY_NEXT_TRAIN is on).
  const { reason: treeRefusal, missing: treeMissing } = await treeMarkerCheck(readTreeMarker, train ? train.tip : sha);
  if (treeRefusal) {
    // Only "no marker yet" (a clean 404, never a read failure or a malformed
    // marker) of a feat-cmux-next commit whose own nightly waits for its tree
    // at install (TREE_AT_INSTALL_LINE).
    if (train || treeMissing !== true) return refuse(treeRefusal);
    const waits = await waitsForTreeAtInstall(readOnce, sha);
    if (waits !== true) {
      return refuse(waits?.error ? `${treeRefusal} (and ${waits.error}, so whether its nightly waits for its tree is unknown)` : treeRefusal);
    }
    core?.notice?.(`${sha} has no tree-commit marker yet; its nightly.yml waits for its own tree at install and publishes only once the marker exists (${TREE_AT_INSTALL_LINE}).`);
  }

  if (debounce && Number.isFinite(minIntervalHours) && minIntervalHours > 0) {
    const { data } = await github.rest.actions.listWorkflowRuns({ owner, repo, workflow_id: 'nightly.yml', branch: TARGET, per_page: 1 });
    const last = data.workflow_runs?.[0];
    if (last) {
      const ageHours = (now() - Date.parse(last.created_at)) / 3_600_000;
      if (ageHours < minIntervalHours) {
        return { action: 'skip', reason: `Debounced: the last ${TARGET} build started ${ageHours.toFixed(2)}h ago (minimum ${minIntervalHours}h).`, sha };
      }
    }
  }

  let current = null;
  try {
    current = (await github.rest.git.getRef({ owner, repo, ref: `heads/${TARGET}` })).data.object.sha;
  } catch (error) {
    if (error.status !== 404) throw error;
  }
  if (current === sha) return { action: 'skip', reason: `${TARGET} is already at ${sha}.`, sha, current };
  const compare = comparer(github, owner, repo);
  const supersededBy = async () => {
    if (!current) return null;
    const { status } = await compare(`${current}...${sha}`);
    if (status !== 'behind') return { status };
    return { status, decision: { action: 'skip', reason: `superseded by newer target: ${TARGET} is already at ${current}, which contains ${sha}; nothing promoted`, sha, current } };
  };
  if (trainFirstParent !== null && trainFirstParent !== current) {
    // A train already contained by a later nightly-next (a delayed or
    // duplicate request) is a no-op like any other contained commit.
    const contained = await supersededBy();
    if (contained?.decision) return contained.decision;
    return refuse(`train commit ${sha} was made on ${trainFirstParent}, but ${TARGET} is at ${current || 'nothing'}; the next train starts from the new head`, { sha, current });
  }

  // The current nightly-next must be an ancestor of the target: compare
  // status "ahead". "identical" was handled above. "behind" means nightly-next
  // already contains the target: a request that arrived after a newer one
  // promoted (2026-10-27: requests for 00:30Z landings dispatched at 04:41Z
  // failed with "is not an ancestor"). It is a no-op, not a failure. Anything
  // else ("diverged") refuses.
  if (current) {
    const contained = await supersededBy();
    if (contained.decision) return contained.decision;
    if (contained.status !== 'ahead') {
      return refuse(`${current} (${TARGET}) is not an ancestor of ${sha} (compare status ${contained.status}); nothing promoted`, { sha, current });
    }
  }

  // G3: release surface.
  let policy;
  try {
    policy = parsePolicy(surfaceText);
  } catch (error) {
    return refuse(error.message);
  }
  if (!requireApproval) {
    return {
      action: 'promote', reason: `G3 and G4 ${G3_G4_SKIPPED}`, sha, current, surfaceFiles: [], landers: [], gates: { G3: G3_G4_SKIPPED, G4: G3_G4_SKIPPED },
    };
  }
  const matches = surfaceMatcher(parseSurface(surfaceText));
  if (!current) {
    if (policy.require_non_lander_approver) {
      return refuse(`${TARGET} does not exist; the commit-author exclusion cannot establish a bounded promotion range`, {
        sha, current, surfaceFiles: ['*'],
      });
    }
    return { action: 'needs-ack', reason: `${TARGET} does not exist; the first promotion needs a release approver`, sha, current, surfaceFiles: ['*'], landers: [] };
  }
  const touches = (file) => matches(file.filename) || Boolean(file.previous_filename && matches(file.previous_filename));

  // Every commit in the range, merges and second parents included.
  const commits = await rangeCommits(compare, current, sha);
  if (!commits) {
    return refuse(`the range ${current}...${sha} has more than ${MAX_RANGE_COMMITS} commits (the per-commit read budget) or the compare API did not list them all`, { sha, current });
  }
  const rangeSet = new Set(commits.map((commit) => commit.sha));

  // G3 from the trees, not from a diff API: compare every surface path's blob
  // in nightly-next and in the target. This is exact for any history shape
  // (a merge that drops the old tip's change included) and has no file cap.
  const dirs = surfaceDirectories(parseSurface(surfaceText));
  const before = await surfaceBlobs(github, owner, repo, current, dirs, matches);
  const after = await surfaceBlobs(github, owner, repo, sha, dirs, matches);
  if (!before || !after) {
    return refuse(`a release surface directory's git tree is truncated; the surface of ${current}...${sha} cannot be compared`, { sha, current });
  }
  const surfaceFiles = [...new Set([...before.keys(), ...after.keys()])].filter((path) => before.get(path) !== after.get(path)).sort();
  if (surfaceFiles.length === 0) {
    return { action: 'promote', reason: 'no release surface file changed', sha, current, surfaceFiles, landers: [] };
  }

  // G4: who landed the surface change: the commits whose own diff touches the
  // surface (a commit whose file list GitHub truncates counts as touching).
  // A change no single commit shows (a merge that kept the other side's
  // version) is attributed to the range's merge commits.
  const detailed = await mapLimit(commits, READ_CONCURRENCY, async (commit) => {
    const full = await retrying(() => commitWithFiles(github, owner, repo, commit.sha), sleep);
    return full || { sha: commit.sha, truncated: true, files: [], parents: commit.parents || [] };
  });
  const touching = detailed.filter((commit) => commit.truncated || commit.files.some(touches));
  // A surface path that no commit's own diff lists changed through a merge
  // resolution: every merge commit in the range is a lander for it.
  const listed = new Set(touching.flatMap((commit) => commit.files.flatMap((file) => [file.filename, file.previous_filename]).filter(Boolean)));
  const anyTruncated = touching.some((commit) => commit.truncated);
  if (!anyTruncated && surfaceFiles.some((path) => !listed.has(path))) {
    for (const commit of detailed) {
      if ((commit.parents || []).length > 1 && !touching.includes(commit)) touching.push(commit);
    }
  }
  if (touching.length === 0) {
    return refuse(`the surface of ${current}...${sha} changed (${surfaceFiles.join(', ')}) but no commit in the range accounts for it`, { sha, current, surfaceFiles });
  }
  const actors = await pushActors(github, owner, repo, compare, new Set(touching.map((commit) => commit.sha)), rangeSet, current);
  const landers = new Set();
  const unresolved = [];
  const landerSets = await mapLimit(touching, READ_CONCURRENCY, (commit) => retrying(() => landersOf(github, owner, repo, commit, actors), sleep));
  touching.forEach((commit, index) => {
    const logins = landerSets[index];
    if (!logins) unresolved.push(commit.sha);
    else logins.forEach((login) => landers.add(login));
  });
  if (unresolved.length && policy.require_non_lander_approver) {
    return refuse(`an author, committer, pull-request lander, or push actor is unknown for ${unresolved.join(', ')}; the landers of the release surface change cannot be established`, { sha, current, surfaceFiles });
  }
  return {
    action: 'needs-ack',
    reason: `${surfaceFiles.length} release surface file(s) changed`,
    sha, current, surfaceFiles, landers: [...landers].sort(),
    touching: touching.map((commit) => commit.sha),
  };
}

// The promote job runs in one concurrency group (nightly-next-promote) without
// cancel-in-progress, so there is one writer. GitHub keeps only one waiting job
// in that group and cancels it when another request arrives, so a late request
// for an older commit can evict the waiting request for a newer one. Each
// promotion request's run title names its commit (nightly.yml `run-name`); keep
// REQUEST_TITLE and that expression in step. QUEUE_EVICTED is the annotation
// GitHub leaves on an evicted job; a request a person cancelled gets a
// different one and stays cancelled.
const REQUEST_TITLE = /^Promote nightly-next to (tick:)?(?:workflow-only:)?([0-9a-f]{40})$/;
const QUEUE_EVICTED = 'Canceling since a higher priority waiting request for nightly-next-promote exists';
const PROMOTE_JOB = 'promote-nightly-next';
const EVICTED_MAX_AGE_MS = 24 * 3_600_000;

// The promotion requests on main that GitHub cancelled in the promote queue in
// the last day (the newest page of cancelled dispatch runs): { runId, sha,
// status: 'evicted' }. Reading the annotation needs `checks: read`.
export async function evictedPromotions({ github, owner, repo, runId, now = () => Date.now(), warn = () => {} }) {
  const { data } = await github.rest.actions.listWorkflowRuns({
    owner, repo, workflow_id: 'nightly.yml', event: 'workflow_dispatch', branch: 'main', status: 'cancelled', per_page: 30,
  });
  const evicted = [];
  for (const run of data.workflow_runs || []) {
    const title = REQUEST_TITLE.exec(run.display_title || '');
    const sha = title?.[2];
    if (!sha || run.id === runId || evicted.some((other) => other.sha === sha)) continue;
    // A landing's evicted request is no more admitted than the request itself.
    if (!onCadence({ tick: Boolean(title[1]), actor: run.triggering_actor?.login })) continue;
    if (now() - Date.parse(run.created_at) > EVICTED_MAX_AGE_MS) continue;
    const jobs = await github.paginate(github.rest.actions.listJobsForWorkflowRun, {
      owner, repo, run_id: run.id, filter: 'latest', per_page: 100,
    });
    const job = jobs.find((candidate) => candidate.name === PROMOTE_JOB);
    if (!job || job.conclusion !== 'cancelled') continue;
    // One run's unreadable annotations (a 403 or 404) skip that run only; the
    // other evicted requests, the ones this scan exists to keep, still count.
    let annotations;
    try {
      ({ data: annotations } = await github.rest.checks.listAnnotations({ owner, repo, check_run_id: job.id, per_page: 100 }));
    } catch (error) {
      if (error.status !== 403 && error.status !== 404) throw error;
      warn(`Could not read whether promotion request run ${run.id} was cancelled in the promote queue (${error.status}); skipping it.`);
      continue;
    }
    if ((annotations || []).some((annotation) => annotation.message === QUEUE_EVICTED)) {
      evicted.push({ runId: run.id, sha, status: 'evicted' });
    }
  }
  return evicted;
}

// Newest request wins. Requests arrive out of order (an older commit's Release
// compile or cmux-tui tree can finish after a newer one's), and GitHub evicts
// the waiting request from the promote queue when another arrives. Before
// deciding, read the requests GitHub evicted (evictedPromotions): a newer
// evicted commit that contains this request's commit is decided before this
// request's own, through the same decide() guard, and a refused one falls back
// to the next newest. It shares this request's debounce. An evicted commit that
// diverges from this request's (neither contains the other) is decided only
// when this request's own commit is refused, newest request first, so the
// evicting request can still move nightly-next to it. An error reading them
// leaves a warning and decides without them; an evicted commit that cannot be
// compared is skipped. The scan runs once: a request evicted while this one
// decides was evicted by a newer arrival, which waits behind this job and
// scans again when it runs. If ordering the evicted commits fails,
// `scanFailed` is set and this request decides its own commit alone.
// (The release-surface-ack waiter that this also read is retired: its jobs in
// nightly.yml never run.)
async function evictedCandidates({ github, core, owner, repo, sha, runId, now }) {
  let evicted = [];
  try {
    evicted = await evictedPromotions({ github, owner, repo, runId, now, warn: (message) => core?.warning?.(message) });
  } catch (error) {
    core?.warning?.(`Could not read the promotion requests cancelled in the promote queue (${error.status || error.message}); deciding without them.`);
  }
  // Commits that contain the request's commit, newest first, and commits that
  // diverge from it, in the order GitHub lists their runs (newest first).
  const containing = [];
  const diverged = [];
  for (const request of evicted) {
    if (request.sha === sha || containing.some((other) => other.sha === request.sha)) continue;
    let status;
    try {
      status = (await github.rest.repos.compareCommitsWithBasehead({ owner, repo, basehead: `${sha}...${request.sha}` })).data.status;
    } catch (error) {
      core?.notice?.(`Skipping the evicted request for ${request.sha} (run ${request.runId}): it cannot be compared with ${sha} (${error.status || error.message}).`);
      continue;
    }
    if (status === 'diverged' && !diverged.includes(request.sha)) diverged.push(request.sha);
    if (status !== 'ahead') continue;
    let at = containing.length;
    for (let i = 0; i < containing.length; i += 1) {
      const order = (await github.rest.repos.compareCommitsWithBasehead({ owner, repo, basehead: `${containing[i].sha}...${request.sha}` })).data.status;
      if (order === 'ahead') { at = i; break; }
    }
    containing.splice(at, 0, request);
  }
  return { containing: containing.map((request) => request.sha), diverged };
}

// The nightly-next cadence: only the 30-minute tick (nightly-next-tick.yml)
// promotes, so a burst of landings starts one build. The tick's dispatch
// carries TICK_PREFIX on the SHA (the dispatch has its maximum of inputs). A
// request without it from LANDING_ACTOR, the GITHUB_TOKEN a feat-cmux-next
// workflow dispatches with, is a landing's: older revisions of
// request-nightly-next.sh (each cmux-tui artifacts run checks out its own
// commit) still send one on every landing, and it is skipped here. A person's
// dispatch (any other actor) is decided as before. The promote job's `if:` in
// nightly.yml applies the same rule first, so a landing's request never joins
// the promote queue, where it would evict the tick's waiting request.
export const TICK_PREFIX = 'tick:';
export const WORKFLOW_ONLY_PREFIX = 'workflow-only:';
export const LANDING_ACTOR = 'github-actions[bot]';

export function onCadence({ tick, actor }) {
  return tick || actor !== LANDING_ACTOR;
}

// promote_nightly_next_sha: [dry-run:][tick:][workflow-only:]<sha>, the prefixes in any order.
export function parseRequest(requested) {
  let rest = (requested || '').trim();
  let dryRun = false;
  let tick = false;
  let workflowOnly = false;
  for (;;) {
    if (rest.startsWith('dry-run:')) { dryRun = true; rest = rest.slice('dry-run:'.length).trim(); }
    else if (rest.startsWith(TICK_PREFIX)) { tick = true; rest = rest.slice(TICK_PREFIX.length).trim(); }
    else if (rest.startsWith(WORKFLOW_ONLY_PREFIX)) { workflowOnly = true; rest = rest.slice(WORKFLOW_ONLY_PREFIX.length).trim(); }
    else break;
  }
  return { sha: rest, dryRun, tick, workflowOnly };
}

// Workflow and release-tooling-only deploy classifier (matches nightly_next_rolling.py).
// Fail closed: any file outside workflow/release tooling + accompanying CI tests/docs,
// any truncated file list (>=300), empty diff, or unread compare returns workflowOnly=false.
export const WORKFLOW_ONLY_PRIMARY_PREFIXES = [
  '.github/',
  'scripts/release/',
  'scripts/ci/',
  'scripts/cmux-next/tests/',
];
export const WORKFLOW_ONLY_PRIMARY_FILES = new Set([
  'scripts/prepare_candidate_plan.py',
  'scripts/stable_candidate_publish.py',
  'scripts/release_preflight_manifest.py',
  'scripts/cmux-next/request-nightly-next.sh',
  'scripts/cmux-next/continue-nightly-next.sh',
  'scripts/cmux-next/release-notes.py',
  'scripts/cmux-next/fetch-release-notes-span.sh',
]);
export const WORKFLOW_ONLY_SUPPORTING_PREFIXES = [
  'tests/',
  'docs/ci/',
  'docs/release/',
];

export function isWorkflowOnlyPrimary(path) {
  return WORKFLOW_ONLY_PRIMARY_FILES.has(path) ||
    WORKFLOW_ONLY_PRIMARY_PREFIXES.some((prefix) => path.startsWith(prefix));
}

export function isWorkflowOnlySupporting(path) {
  return WORKFLOW_ONLY_SUPPORTING_PREFIXES.some((prefix) => path.startsWith(prefix));
}

export function classifyWorkflowOnlyFiles(files) {
  if (!Array.isArray(files) || files.length === 0) {
    return { workflowOnly: false, reason: 'no changed files in range' };
  }
  if (files.length >= 300) {
    return { workflowOnly: false, reason: 'compare file list may be truncated (>=300 files)' };
  }
  let primary = 0;
  for (const file of files) {
    const paths = [file?.filename, file?.previous_filename].filter(Boolean);
    if (paths.length === 0) return { workflowOnly: false, reason: 'entry missing filename' };
    for (const path of paths) {
      if (isWorkflowOnlyPrimary(path)) primary += 1;
      else if (!isWorkflowOnlySupporting(path)) {
        return { workflowOnly: false, reason: `${path} is outside workflow/release tooling` };
      }
    }
  }
  if (primary === 0) {
    return { workflowOnly: false, reason: 'no workflow or release-tooling file changed' };
  }
  return {
    workflowOnly: true,
    reason: `${files.length} file(s), all workflow/release tooling (0 app source changes)`,
  };
}

export async function isWorkflowOnlyRange({ github, core, owner, repo, current, sha }) {
  if (!current || !sha || !/^[0-9a-f]{40}$/.test(sha)) {
    return { workflowOnly: false, reason: 'missing or invalid range boundary' };
  }
  try {
    const { data } = await github.rest.repos.compareCommitsWithBasehead({
      owner, repo, basehead: `${current}...${sha}`, per_page: 1, page: 1,
    });
    if (data?.status !== 'ahead') {
      return { workflowOnly: false, reason: `compare status is ${data?.status || 'unknown'}` };
    }
    return classifyWorkflowOnlyFiles(data.files);
  } catch (error) {
    core?.warning?.(`Could not classify ${current.slice(0, 12)}...${sha.slice(0, 12)} for workflow-only bypass (${error.status || error.message}); keeping cadence wait.`);
    return { workflowOnly: false, reason: 'compare failed' };
  }
}

// The promote job's decision for one dispatch: the cadence gate, then
// decideNewest(). Workflow/release-tooling-only commits bypass tickGapWait and
// queuedResolverWait so workflow deploys advance nightly-next immediately
// without waiting behind Nightly app-build slots or cadence spacing.
export async function decideRequest({ requested, actor, minGapMinutes = 0, ...rest }) {
  const { sha, dryRun, tick, workflowOnly } = parseRequest(requested);
  if (!onCadence({ tick, actor })) {
    return {
      decision: { action: 'skip', reason: `per-landing request for ${sha}; the 30-minute nightly-next tick (nightly-next-tick.yml) promotes`, sha },
      requested: sha, scanFailed: false, dryRun, tick, workflowOnly,
    };
  }
  if (tick) {
    const wait = await tickGapWait({ ...rest, minGapMinutes });
    if (wait) {
      let bypass = false;
      if (workflowOnly) {
        let current = null;
        try {
          current = (await rest.github.rest.git.getRef({ owner: rest.owner, repo: rest.repo, ref: `heads/${TARGET}` })).data.object.sha;
        } catch {
          current = null;
        }
        const wf = await isWorkflowOnlyRange({ ...rest, current, sha });
        if (wf.workflowOnly) {
          bypass = true;
          rest.core?.notice?.(`Workflow-only deploy (${wf.reason}); bypassing tick gap (${wait}).`);
        }
      }
      if (!bypass) {
        return { decision: { action: 'skip', reason: wait, sha }, requested: sha, scanFailed: false, dryRun, tick, workflowOnly };
      }
    }
  }
  const result = await decideNewest({ ...rest, sha });
  const { decision } = result;
  if (tick && actor?.endsWith('[bot]') && Number.isFinite(minGapMinutes) && minGapMinutes > 0 &&
      decision.action === 'promote' && decision.current) {
    const reason = await queuedResolverWait({ ...rest, current: decision.current });
    if (reason) {
      let bypass = false;
      if (workflowOnly) {
        const wf = await isWorkflowOnlyRange({ ...rest, current: decision.current, sha: decision.sha });
        if (wf.workflowOnly) {
          bypass = true;
          rest.core?.notice?.(`Workflow-only deploy (${wf.reason}); bypassing queued-resolver wait (${reason}).`);
        }
      }
      if (!bypass) {
        return { ...result, decision: { action: 'skip', reason, sha: decision.sha, current: decision.current }, dryRun, tick, workflowOnly };
      }
    }
  }
  return { ...result, dryRun, tick, workflowOnly };
}

// The tick can spend longer in the writer queue than the cadence. Moving
// the ref before the current resolver starts makes it yield without a build
// (49331473183, 49334635853, 49337388434). Give an already queued resolver
// one normal cadence (10 min) to show pressure, then protect it only through
// the first 30 min of its push. A started job, a retry or an unreadable
// queue leaves the normal decision alone. Never wait for a quota reset here.
async function queuedResolverWait({ github, core, owner, repo, current, now = () => Date.now() }) {
  try {
    const request = { signal: AbortSignal.timeout(5000), skipQuotaWait: true };
    const { data } = await github.request('GET /repos/{owner}/{repo}/actions/workflows/{workflow_id}/runs', {
      owner, repo, workflow_id: 'nightly.yml', branch: TARGET, event: 'push', per_page: 1, request,
    });
    const run = data.workflow_runs?.[0];
    if (!run?.id || run.head_branch !== TARGET || run.head_sha !== current || run.event !== 'push' ||
        run.run_attempt !== 1 || run.status !== 'in_progress') return '';
    const created = Date.parse(run.created_at);
    const age = now() - created;
    if (!(age >= 10 * 60_000 && age < 30 * 60_000)) return '';
    const jobs = await github.request('GET /repos/{owner}/{repo}/actions/runs/{run_id}/jobs', {
      owner, repo, run_id: run.id, filter: 'latest', per_page: 100, request,
    });
    const resolver = jobs.data.jobs.find(job => job.name === 'resolve-nightly-cmux-tui-client');
    const queued = Date.parse(resolver?.created_at);
    if (resolver?.status === 'queued' && queued >= created && now() - queued >= 10 * 60_000 && now() - created < 30 * 60_000) {
      return `${TARGET} run ${run.id} still has its resolver queued; recheck on the next tick (30 min limit from push)`;
    }
  } catch (error) {
    core?.warning?.(`Could not read the ${TARGET} resolver queue (${error.status || error.message}); keeping the promotion decision.`);
  }
  return '';
}

// The tick's even cadence, held in the one writer. The rolling rule in
// nightly-next-tick.yml spaces the starts, but a one-commit tick dispatch
// (inputs.sha) skips it and runs in its own concurrency group, so its request
// could land right behind the regular tick's: on 2026-11-30 nightly-next moved
// to db279424 at 13:21:33 and to 6666eeb9 at 13:22:09, two builds 30 s apart
// (Leo: "at least evenly space them out a bit instead of nothing for 3 hours
// then 3 at once?"). Every tick request is serialized here, so this job skips
// one when nightly-next last moved under minGapMinutes ago (the activity API
// stamps the ref update itself; the push run is created up to a minute later).
// The next tick asks again for the newest buildable commit. A person's
// dispatch is not held. A failed read does not hold the request either.
export async function tickGapWait({ github, core, owner, repo, minGapMinutes = 0, now = () => Date.now() }) {
  if (!Number.isFinite(minGapMinutes) || minGapMinutes <= 0) return '';
  let last;
  try {
    const { data } = await github.request('GET /repos/{owner}/{repo}/activity', {
      owner, repo, ref: `refs/heads/${TARGET}`, per_page: 1,
    });
    last = (data || [])[0];
  } catch (error) {
    core?.warning?.(`Could not read when ${TARGET} last moved (${error.status || error.message}); deciding without the tick gap.`);
    return '';
  }
  const at = Date.parse(last?.timestamp || '');
  if (!Number.isFinite(at)) return '';
  const minutes = (now() - at) / 60_000;
  if (minutes >= minGapMinutes) return '';
  return `${TARGET} moved ${minutes.toFixed(1)} min ago (to ${(last.after || '').slice(0, 12)}), under the tick gap of ${minGapMinutes} min; the next tick promotes the newest buildable commit`;
}

export async function decideNewest({ github, core, owner, repo, sha, runId, ...rest }) {
  let candidates;
  try {
    candidates = await evictedCandidates({ github, core, owner, repo, sha, runId, now: rest.now });
  } catch (error) {
    core?.warning?.(`Could not order the other nightly-next promotion requests (${error.status || error.message}); deciding ${sha} without them.`);
    return { decision: await decide({ github, core, owner, repo, sha, ...rest }), requested: sha, scanFailed: true };
  }
  // A successful decision can still be a fallback to an older SHA (e.g.
  // a red golden compile). Keep that already-admitted decision as a floor,
  // but give newer requests a chance before returning it. A no-op covers
  // the current target, not merely the older SHA that led to the no-op.
  let fallback = null;
  const result = (decision) => ({ decision, requested: sha, scanFailed: false });
  const covered = (decision) => decision.action === 'skip' && decision.current ? decision.current : decision.sha;
  const advances = async (candidate) => {
    const previous = covered(fallback);
    if (!candidate || candidate === previous) return false;
    try {
      return (await github.rest.repos.compareCommitsWithBasehead({ owner, repo, basehead: `${previous}...${candidate}` })).data.status === 'ahead';
    } catch (error) {
      core?.warning?.(`Could not compare admitted fallback ${previous} with ${candidate} (${error.status || error.message}); keeping the admitted fallback.`);
      return false;
    }
  };
  for (const target of candidates.containing) {
    if (fallback && !(await advances(target))) return result(fallback);
    core?.notice?.(`An evicted request targets ${target}, which contains ${sha}; deciding ${target}.`);
    const attempt = await decide({ github, core, owner, repo, sha: target, ...rest });
    if (attempt.action !== 'refuse') {
      // An exact decision, or a global debounce, retains its existing priority.
      if (!attempt.sha || attempt.sha === target || (attempt.action === 'skip' && !attempt.current)) return result(attempt);
      if (!fallback || await advances(covered(attempt))) fallback = attempt;
      core?.notice?.(`${target} fell back to ${attempt.sha}; checking whether a later candidate can advance beyond ${covered(fallback)}.`);
      continue;
    }
    core?.notice?.(`${target} is refused (${attempt.reason}); trying the next commit.`);
  }
  if (fallback && !(await advances(sha))) return result(fallback);
  const decision = await decide({ github, core, owner, repo, sha, ...rest });
  if (fallback) {
    if (decision.action === 'refuse') {
      core?.notice?.(`${sha} is refused (${decision.reason}); keeping the admitted fallback ${fallback.sha}.`);
      return result(fallback);
    }
    if (decision.sha === sha || (decision.action === 'skip' && !decision.current) || await advances(covered(decision))) return result(decision);
    return result(fallback);
  }
  if (decision.action === 'refuse') {
    for (const target of candidates.diverged) {
      core?.notice?.(`${sha} is refused; an evicted request targets ${target}, which diverges from it; deciding ${target}.`);
      const attempt = await decide({ github, core, owner, repo, sha: target, ...rest });
      if (attempt.action !== 'refuse') return { decision: attempt, requested: sha, scanFailed: false };
      core?.notice?.(`${target} is refused (${attempt.reason}).`);
    }
  }
  return { decision, requested: sha, scanFailed: false };
}

export async function approvedBy({ github, owner, repo, runId, environment = ACK_ENVIRONMENT }) {
  const { data } = await github.request('GET /repos/{owner}/{repo}/actions/runs/{run_id}/approvals', { owner, repo, run_id: runId });
  return (data || [])
    .filter((entry) => entry.state === 'approved' && (entry.environments || []).some((env) => env.name === environment))
    .map((entry) => entry.user?.login)
    .filter(Boolean);
}

export function ackDecision({ decision, approvers, triggeringActor, expectedCurrent, requireNonLander = false }) {
  if (decision.action === 'skip') return { ok: true, move: false, reason: decision.reason };
  if (decision.action === 'promote') return { ok: true, move: true, reason: 'no release surface file changed any more' };
  if (decision.action !== 'needs-ack') return { ok: false, reason: decision.reason };
  if (expectedCurrent && decision.current !== expectedCurrent) {
    return { ok: false, reason: `${TARGET} moved from ${expectedCurrent} to ${decision.current} after the approval was requested; request the promotion again` };
  }
  if (!requireNonLander) {
    if (approvers.length === 0) return { ok: false, reason: 'no approval in the approval environment' };
    return { ok: true, move: true, reason: `approved by ${approvers.join(', ')} (lander rule off)`, approver: approvers[0] };
  }
  const blocked = new Set([...(decision.landers || []), triggeringActor].filter(Boolean));
  const valid = approvers.filter((login) => !blocked.has(login));
  if (valid.length === 0) {
    return { ok: false, reason: `no approval by a release approver who did not land the range (approvers: ${approvers.join(', ') || 'none'}; landers: ${[...blocked].join(', ')})` };
  }
  return { ok: true, move: true, reason: `approved by ${valid.join(', ')}`, approver: valid[0] };
}

export async function move({ writer, github = writer, owner, repo, decision }) {
  const { sha, current } = decision;
  // Compare and swap: refuse when nightly-next moved after the decision.
  let now = null;
  try {
    now = (await github.rest.git.getRef({ owner, repo, ref: `heads/${TARGET}` })).data.object.sha;
  } catch (error) {
    if (error.status !== 404) throw error;
  }
  if (now !== (current || null)) {
    throw new Error(`${TARGET} is at ${now} but the decision was made at ${current}; request the promotion again`);
  }
  if (!current) {
    await writer.rest.git.createRef({ owner, repo, ref: `refs/heads/${TARGET}`, sha });
  } else {
    // Never a force update: GitHub refuses a non-fast-forward move as well.
    await writer.rest.git.updateRef({ owner, repo, ref: `heads/${TARGET}`, sha, force: false });
  }
  return `Promoted ${TARGET} to ${sha}; its push run publishes it.`;
}

export function summary(decision) {
  const lines = [
    `### nightly-next promotion: ${decision.action}`,
    '',
    `- SHA: \`${decision.sha || ''}\``,
    `- current nightly-next: \`${decision.current || 'none'}\``,
    `- reason: ${decision.reason}`,
  ];
  if (decision.gates) {
    lines.push(...Object.entries(decision.gates).map(([gate, result]) => `- ${gate}: ${result}`));
  }
  if (decision.surfaceFiles?.length) {
    lines.push('- release surface files changed:', ...decision.surfaceFiles.map((file) => `  - \`${file}\``));
  }
  if (decision.landers?.length) lines.push(`- landers (cannot approve): ${decision.landers.join(', ')}`);
  if (decision.action === 'needs-ack') {
    lines.push('', `Review the range \`${decision.current}...${decision.sha}\` before you approve the ${ACK_ENVIRONMENT} deployment.`);
  }
  return `${lines.join('\n')}\n`;
}
