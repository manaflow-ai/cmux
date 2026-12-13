// nightly.yml report-nightly-failure: name the pull requests that likely broke a nightly.
// Leo, 2026-11-30: "all these nightlies breaking i hope we have better compilable/buildable checkers".
// The failure issue listed failed jobs only; whoever read it had to find the change by hand. This reads
// the commits from the last published build (the channel's release tag) to the failed head, and the
// failed steps of this run, and lists each pull request in that range, the ones whose files reach the
// failed step's inputs first.

// A failed step's kind, from its name. Order matters: the first match wins.
const KINDS = [
  { kind: 'notices', pattern: /notice|licen[cs]e/i },
  { kind: 'cmux-tui client', pattern: /cmux-tui|capabilit|acpmux|daemon/i },
  { kind: 'web bundles', pattern: /web ?bundle|webview/i },
  { kind: 'iPhone host', pattern: /iphone|optchat|chief|\biOS\b/i },
  { kind: 'launch', pattern: /launch|smoke/i },
  { kind: 'Release compile', pattern: /compile|xcodebuild|build .*app|archive/i },
];

// The paths whose change can break each kind. The workflow and its scripts can break any of them.
const ALWAYS = [/^\.github\/workflows\/nightly\.yml$/, /^scripts\/ci\/nightly/];
const PATHS = {
  'notices': [/(^|\/)Cargo\.(toml|lock)$/, /(^|\/)package\.json$/, /(^|\/)(bun\.lockb?|pnpm-lock\.yaml|package-lock\.json)$/, /notice/i, /licen[cs]e/i, /^ghostty/, /^vendor\//],
  'cmux-tui client': [/^cmux-tui\//, /^plans\/cmux-next\/daemon-capabilities\.json$/, /^scripts\/cmux-next\//],
  'web bundles': [/^webviews\//, /^web\//, /^clients\/ts\//, /(^|\/)package\.json$/, /(^|\/)(bun\.lockb?|pnpm-lock\.yaml)$/],
  'iPhone host': [/^cmux-next-ios\//, /^Packages\/iOS\//, /^cmux-tui\//],
  'launch': [/^Packages\//, /^App\//, /^Native\//, /\.swift$/, /^cmux-tui\//, /^webviews\//],
  'Release compile': [/^Packages\//, /^App\//, /^Native\//, /\.swift$/, /\.xcodeproj\//, /(^|\/)Package\.(swift|resolved)$/, /^cmux-tui\//, /^ghostty/, /^vendor\//],
};

function stepKind(name) {
  const hit = KINDS.find(({ pattern }) => pattern.test(String(name || '')));
  return hit ? hit.kind : null;
}

function touches(kind, files) {
  const patterns = [...ALWAYS, ...(PATHS[kind] || [])];
  return files.some((f) => patterns.some((p) => p.test(f)));
}

// One entry per commit: its pull request (a squash merge's "(#N)"), subject, author and files.
function describe(commit) {
  const subject = String(commit.message || '').split('\n')[0];
  const numbers = [...subject.matchAll(/\(#(\d+)\)/g)].map((m) => Number(m[1]));
  return { sha: commit.sha, subject, pr: numbers.length ? numbers[numbers.length - 1] : null, author: commit.author || '', files: commit.files || [] };
}

// Newest first; the ones that reach a failed kind's inputs ahead of the rest.
function rank(commits, kinds) {
  const rows = commits.map(describe).reverse();
  const known = kinds.filter((k) => PATHS[k]);
  if (!known.length) return { likely: [], rest: rows };
  const likely = [];
  const rest = [];
  for (const row of rows) {
    const hit = known.filter((k) => touches(k, row.files));
    (hit.length ? likely : rest).push({ ...row, kinds: hit });
  }
  return { likely, rest };
}

function line(row, repoUrl) {
  const what = row.pr ? `#${row.pr}` : `${repoUrl}/commit/${row.sha.slice(0, 12)}`;
  const why = row.kinds && row.kinds.length ? ` (touches ${row.kinds.join(', ')} inputs)` : '';
  return `- ${what} ${row.subject.replace(/\s*\(#\d+\)\s*$/, '')}${row.author ? ` by ${row.author}` : ''}${why}`;
}

function section({ base, head, failedSteps, kinds, ranked, truncated, repoUrl }) {
  const out = [];
  const steps = failedSteps.length ? failedSteps.map((s) => `${s.job} / ${s.step}`).join('; ') : 'none read';
  out.push(`Failed steps: ${steps}.`);
  out.push(`Changes since the last published build: ${repoUrl}/compare/${base}...${head}`);
  const cap = 25;
  if (ranked.likely.length) {
    out.push('', `Likely culprits (they change the inputs of ${kinds.join(', ')}), newest first:`);
    out.push(...ranked.likely.slice(0, cap).map((r) => line(r, repoUrl)));
  } else if (kinds.length) {
    out.push('', `No change in the range touches the inputs of ${kinds.join(', ')}; an infrastructure failure is likely.`);
  }
  const rest = ranked.rest.slice(0, cap);
  if (rest.length) {
    out.push('', ranked.likely.length || kinds.length ? 'Also in the range:' : 'In the range, newest first:');
    out.push(...rest.map((r) => line(r, repoUrl)));
    if (ranked.rest.length > cap) out.push(`- and ${ranked.rest.length - cap} more`);
  }
  if (truncated) out.push('', 'The range is longer than the commits read; the compare link has all of it.');
  return out.join('\n');
}

// The failed steps of this run's failed jobs (latest attempt of each job).
async function failedStepsOf(github, owner, repo, runId) {
  const jobs = await github.paginate(github.rest.actions.listJobsForWorkflowRun, { owner, repo, run_id: runId, per_page: 100 });
  const out = [];
  for (const job of jobs) {
    if (job.conclusion !== 'failure') continue;
    for (const step of job.steps || []) if (step.conclusion === 'failure') out.push({ job: job.name, step: step.name });
  }
  return out;
}

// Never throws: a reporter that cannot name suspects still files the failure.
// baseTag is the channel's release tag (nightly-next, nightly): it marks the last published build. A
// branch of the same name exists, so it is read as a tag, never handed to compare by name.
async function suspects(args) {
  // Bounded: the failure report waits on GitHub's rate limit for up to 50 min and must still be filed.
  const budgetMs = args.budgetMs || 4 * 60 * 1000;
  let timer;
  const late = new Promise((resolve) => { timer = setTimeout(() => resolve(null), budgetMs); });
  const text = await Promise.race([named({ ...args, deadline: Date.now() + budgetMs - 30 * 1000 }), late]);
  clearTimeout(timer);
  if (text === null) args.core.warning(`Naming the suspect pull requests took over ${Math.round(budgetMs / 1000)} s; the report goes without them.`);
  return text || '';
}

async function named({ github, core, owner, repo, runId, baseTag, head, repoUrl, deadline, maxCommits = 150 }) {
  try {
    if (!baseTag || !head) return '';
    const { data: tag } = await github.rest.git.getRef({ owner, repo, ref: `tags/${baseTag}` });
    let base = tag.object.sha;
    if (tag.object.type === 'tag') base = (await github.rest.git.getTag({ owner, repo, tag_sha: base })).data.object.sha;
    if (base === head) return '';
    let failedSteps = [];
    try {
      failedSteps = await failedStepsOf(github, owner, repo, runId);
    } catch (error) {
      core.warning(`Could not read this run's failed steps (${error.message}); listing the range without a kind.`);
    }
    const kinds = [...new Set(failedSteps.map((s) => stepKind(s.step) || stepKind(s.job)).filter(Boolean))];
    // compare lists at most 250 commits, oldest first, 100 a page.
    let all = [];
    let total = 0;
    for (let page = 1; page <= 3; page += 1) {
      const { data } = await github.rest.repos.compareCommitsWithBasehead({ owner, repo, basehead: `${base}...${head}`, per_page: 100, page });
      total = data.total_commits || 0;
      all.push(...(data.commits || []));
      if ((data.commits || []).length < 100) break;
    }
    const seen = all.length;
    all = all.filter((c) => (c.parents || []).length < 2);
    const truncated = total > seen || all.length > maxCommits;
    const picked = all.slice(-maxCommits);
    const commits = [];
    let unread = 0;
    for (const c of picked) {
      let files = [];
      if (kinds.length && Date.now() > deadline) unread += 1;
      else if (kinds.length) {
        try {
          const { data: full } = await github.rest.repos.getCommit({ owner, repo, ref: c.sha, per_page: 300 });
          files = (full.files || []).map((f) => f.filename);
        } catch (error) {
          core.warning(`Could not read ${c.sha.slice(0, 12)}'s files (${error.message}).`);
        }
      }
      commits.push({ sha: c.sha, message: c.commit && c.commit.message, author: (c.author && c.author.login) || (c.commit && c.commit.author && c.commit.author.name) || '', files });
    }
    if (unread) core.warning(`${unread} commits' files were not read in time; they are listed with the rest.`);
    return section({ base, head, failedSteps, kinds, ranked: rank(commits, kinds), truncated: truncated || unread > 0, repoUrl });
  } catch (error) {
    core.warning(`Could not name the suspect pull requests (${error.message}).`);
    return '';
  }
}

module.exports = { suspects, stepKind, rank, section, describe, touches };
