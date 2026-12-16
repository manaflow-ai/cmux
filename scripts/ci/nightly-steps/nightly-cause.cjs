// The cause of a failed nightly run, by the same rules as scripts/ci/nightly_status.py
// (scripts/ci/nightly-steps/nightly-cause-classes.json), and how far the published nightly-next build trails feat-cmux-next.
const fs = require('fs');
const path = require('path');

function table() {
  const file = path.join(__dirname, 'nightly-cause-classes.json');
  return fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : {};
}

function rules() {
  return table().rules || [];
}

function matches(rule, job, step, text) {
  return !(rule.job && !new RegExp(rule.job, 'i').test(job || ''))
    && !(rule.step && !new RegExp(rule.step, 'i').test(step || ''))
    && !(rule.text && !new RegExp(rule.text, 'i').test(text || ''));
}

// The failure class a person reads first (npm-proxy, runner-lost, disk-full, ...): the table's `kinds`, first match wins.
function kindOf(job, step, text, list = table().kinds || []) {
  const rule = list.find((r) => matches(r, job, step, text));
  return rule ? rule.kind : 'other';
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
const ERROR = /##\[error\]|(^|\s)(red: |error[:[]|Error:|fatal:|FAIL)|refused|stale-in-pin|floor/;
const NOISE = /Process completed with exit code|^glaeda-|^cmux-ws-clean|^runner_job_meter/;

function errorLines(log, limit = 4) {
  const out = [];
  for (const raw of String(log || '').split('\n')) {
    const line = raw.replace(/\x1b\[[0-9;]*m/g, '').slice(29).trim();
    if (ERROR.test(line) && !NOISE.test(line)) out.push(line.slice(0, 300));
    if (out.length >= limit) break;
  }
  return out;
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
    // A lost runner leaves no log, only the job's annotation: read it so the class names the host, not the step.
    let notes = [];
    try {
      const { data } = await github.rest.checks.listAnnotations({ owner, repo, check_run_id: job.id, per_page: 50 });
      notes = (data || []).filter((a) => a.annotation_level === 'failure').map((a) => String(a.message || '').slice(0, 300));
    } catch (error) {
      core.warning(`could not read ${job.name}'s annotations (${error.message})`);
    }
    // The lost-runner shape needs no annotation read (the report job has no checks: read): the job ended while one of
    // its steps never did (cmuxterm-hq docs/handbook/runner-lost-mid-step.md).
    const open = (job.steps || []).find((s) => s.started_at && !s.completed_at);
    if (open && !notes.some((n) => /lost communication|shutdown signal/i.test(n))) {
      notes.push(`The self-hosted runner lost communication with the server (${job.runner_name || 'its runner'} stopped in step ${open.name}).`);
    }
    const text = errors.concat(notes).join('\n');
    const klass = classify(job.name, step, text);
    const kind = kindOf(job.name, step, text);
    if (!errors.length) errors = notes.filter((n) => !/^Process completed with exit code/.test(n)).slice(0, 4);
    return { job: job.name, step, klass, kind, errors, key: `${klass}|${job.name}|${step}` };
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

module.exports = { cause, staleHours, classify, kindOf, errorLines };
