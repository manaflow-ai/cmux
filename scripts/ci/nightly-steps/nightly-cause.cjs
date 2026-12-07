// The cause of a failed nightly run, by the same rules as scripts/ci/nightly_status.py
// (scripts/ci/nightly-steps/nightly-cause-classes.json), and how far the published nightly-next build trails feat-cmux-next.
const fs = require('fs');
const path = require('path');

function rules() {
  for (const dir of [__dirname]) {
    const file = path.join(dir, 'nightly-cause-classes.json');
    if (fs.existsSync(file)) return JSON.parse(fs.readFileSync(file, 'utf8')).rules;
  }
  return [];
}

function classify(job, step, text, list = rules()) {
  for (const rule of list) {
    if (rule.job && !new RegExp(rule.job, 'i').test(job || '')) continue;
    if (rule.step && !new RegExp(rule.step, 'i').test(step || '')) continue;
    if (rule.text && !new RegExp(rule.text, 'i').test(text || '')) continue;
    return rule.class;
  }
  return 'other';
}

const REPORTERS = /report|close-nightly-failure|fixit|retry-nightly-next|wake-/i;
// error: only at a line's start or after a compiler's `file:line:col: `, not a Swift `_ error: Error` parameter.
const ERROR = /##\[error\]|(^|: )(error[:[])|(^|\s)(red: |Error:|fatal:|FAIL)|refused: |stale-in-pin|GB floor/;
const NOISE = /Process completed with exit code|^glaeda-|^cmux-ws-clean|^runner_job_meter|^gh-refused\t|^\s*echo /;
// The build pinned its own FFI release after the op check named the committed pin stale (#73593): those lines are not the failure.
const FFI_REPINNED = /app-ffi-op-pin: ok:|app FFI tip pin: this build links/;

function errorLines(log, limit = 4) {
  let out = [];
  for (const raw of String(log || '').split('\n')) {
    const line = raw.replace(/\x1b\[[0-9;]*m/g, '').slice(29).trim();
    if (FFI_REPINNED.test(line)) out = out.filter((kept) => !kept.includes('stale-in-pin'));
    else if (ERROR.test(line) && !NOISE.test(line)) out.push(line.slice(0, 300));
  }
  return out.slice(0, limit);
}

async function cause({ github, core, owner, repo, runId }) {
  try {
    const jobs = await github.paginate(github.rest.actions.listJobsForWorkflowRun, { owner, repo, run_id: runId, per_page: 100 });
    let failed = jobs.filter((j) => (j.conclusion === 'failure' || j.conclusion === 'timed_out') && !REPORTERS.test(j.name));
    if (!failed.length) failed = jobs.filter((j) => j.conclusion === 'cancelled');
    if (!failed.length) return null;
    const job = failed.reduce((a, b) => ((a.started_at || '') <= (b.started_at || '') ? a : b));
    const step = ((job.steps || []).find((s) => s.conclusion === 'failure') || {}).name || '';
    let errors = [];
    try {
      const { data } = await github.rest.actions.downloadJobLogsForWorkflowRun({ owner, repo, job_id: job.id });
      errors = errorLines(typeof data === 'string' ? data : Buffer.from(data).toString('utf8'));
    } catch (error) {
      core.warning(`could not read ${job.name}'s log (${error.message}); classifying by its step`);
    }
    const klass = classify(job.name, step, errors.join('\n'));
    return { job: job.name, step, klass, errors, key: `${klass}|${job.name}|${step}` };
  } catch (error) {
    core.warning(`could not classify this run's failure (${error.message})`);
    return null;
  }
}

// Hours from the published nightly-next build (its newest arm64 DMG) to feat-cmux-next's tip commit; null when unknown.
async function staleHours({ github, core, owner, repo }) {
  try {
    const { data: release } = await github.rest.repos.getReleaseByTag({ owner, repo, tag: 'nightly-next' });
    const dmgs = (release.assets || []).filter((a) => /cmux-nightly-next-macos-arm64-\d+\.dmg$/.test(a.name)).map((a) => a.updated_at).sort();
    if (!dmgs.length) return null;
    const { data: branch } = await github.rest.repos.getBranch({ owner, repo, branch: 'feat-cmux-next' });
    return (Date.parse(branch.commit.commit.committer.date) - Date.parse(dmgs[dmgs.length - 1])) / 3600000;
  } catch (error) {
    core.warning(`could not read how far nightly-next trails feat-cmux-next (${error.message})`);
    return null;
  }
}

module.exports = { cause, staleHours, classify, errorLines };
