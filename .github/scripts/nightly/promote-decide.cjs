// nightly.yml promote-nightly-next: "Decide the promotion" (actions/github-script).
// Moved out of the workflow to keep nightly.yml under GitHub's workflow file size limit
// (tests/test_ci_workflow_file_size.py); the step's env: still sets every input. The step calls this with the
// same names github-script gives an inline script (plus process, the global one, so a test harness can pass
// its own), so the script below runs unchanged.
module.exports = async ({require, github, context, core, getOctokit, process}) => {
const fs = require('fs');
const guard = await import(`${process.env.GITHUB_WORKSPACE}/scripts/ci/promote-nightly-next.mjs`);
const { owner, repo } = context.repo;
// The dispatch already has its maximum of inputs, so a dry run is
// the "dry-run:" prefix on the SHA.
const requested = (process.env.REQUESTED_SHA || '').trim();
const dryRun = requested.startsWith('dry-run:');
const sha = dryRun ? requested.slice('dry-run:'.length).trim() : requested;
// The newest request wins (guard.decideNewest): `decision.sha` may be
// a newer commit that an earlier request waits to promote.
const { decision, scanFailed } = await guard.decideNewest({
  github, core, owner, repo, sha, runId: context.runId,
  surfaceText: fs.readFileSync(`${process.env.GITHUB_WORKSPACE}/.github/release-surface.txt`, 'utf8'),
  debounce: process.env.DEBOUNCE === 'true',
  minIntervalHours: Number(process.env.MIN_INTERVAL_HOURS),
  // G1' for a train commit: main's train script rebuilds its tree.
  verifyTrain: guard.trainVerifier(`${process.env.GITHUB_WORKSPACE}/scripts/ci/nightly_next_train.py`, { cwd: process.env.GITHUB_WORKSPACE }),
});
await core.summary.addRaw(`${dryRun ? '**Dry run: nothing moves.**\n\n' : ''}${decision.sha && decision.sha !== sha ? `Requested \`${sha}\`.\n\n` : ''}${guard.summary(decision)}`).write();
core.setOutput('dry_run', dryRun ? 'true' : 'false');
core.setOutput('sha', decision.sha || sha);
core.setOutput('scan_failed', scanFailed ? 'true' : 'false');
core.setOutput('action', decision.action);
core.setOutput('current', decision.current || '');
core.setOutput('decision', JSON.stringify(decision));
if (decision.action === 'refuse') core.setFailed(decision.reason);
else core.notice(`${decision.action}: ${decision.reason}`);
};
