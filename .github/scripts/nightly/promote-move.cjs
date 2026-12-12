// nightly.yml promote-nightly-next and promote-nightly-next-acked: "Move nightly-next" (actions/github-script).
// Moved out of the workflow to keep nightly.yml under GitHub's workflow file size limit
// (tests/test_ci_workflow_file_size.py); the step's env: still sets every input. The step calls this with the
// same names github-script gives an inline script (plus process, the global one, so a test harness can pass
// its own), so the script below runs unchanged.
module.exports = async ({require, github, context, core, getOctokit, process}) => {
const guard = await import(`${process.env.GITHUB_WORKSPACE}/scripts/ci/promote-nightly-next.mjs`);
const { owner, repo } = context.repo;
const writer = getOctokit(process.env.APP_TOKEN);
core.notice(await guard.move({ writer, github, owner, repo, decision: JSON.parse(process.env.DECISION) }));
};
