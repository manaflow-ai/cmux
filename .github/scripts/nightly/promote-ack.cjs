// nightly.yml promote-nightly-next-acked: "Decide again and check the approver" (actions/github-script).
// Moved out of the workflow to keep nightly.yml under GitHub's workflow file size limit
// (tests/test_ci_workflow_file_size.py); the step's env: still sets every input. The step calls this with the
// same names github-script gives an inline script (plus process, the global one, so a test harness can pass
// its own), so the script below runs unchanged.
module.exports = async ({require, github, context, core, getOctokit, process}) => {
const fs = require('fs');
const guard = await import(`${process.env.GITHUB_WORKSPACE}/scripts/ci/promote-nightly-next.mjs`);
const { owner, repo } = context.repo;
const decision = await guard.decide({
  github, core, owner, repo,
  // This job checks an approval, so it needs G3 and G4.
  requireApproval: true,
  sha: (process.env.REQUESTED_SHA || '').trim(),
  surfaceText: fs.readFileSync(`${process.env.GITHUB_WORKSPACE}/.github/release-surface.txt`, 'utf8'),
  verifyTrain: guard.trainVerifier(`${process.env.GITHUB_WORKSPACE}/scripts/ci/nightly_next_train.py`, { cwd: process.env.GITHUB_WORKSPACE }),
});
const approvers = await guard.approvedBy({ github, owner, repo, runId: context.runId });
const policy = guard.parsePolicy(fs.readFileSync(`${process.env.GITHUB_WORKSPACE}/.github/release-surface.txt`, 'utf8'));
const result = guard.ackDecision({
  decision, approvers,
  requireNonLander: policy.require_non_lander_approver,
  triggeringActor: context.payload?.sender?.login || process.env.GITHUB_TRIGGERING_ACTOR,
  expectedCurrent: process.env.EXPECTED_CURRENT,
});
await core.summary.addRaw(guard.summary(decision)).addRaw(`\n- approval: ${result.reason}\n`).write();
if (!result.ok) {
  core.setFailed(result.reason);
  return;
}
if (result.move) core.setOutput('decision', JSON.stringify(decision));
core.notice(result.reason);
};
