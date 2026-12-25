# cmux-next.yml: job `request-cmux-next-dev-publish`, step "Dispatch with GITHUB_TOKEN, waiting through a rate limit"

Moved out of `.github/workflows/cmux-next.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Why: 2026-11-24-request-cmux-next-dev-publish-1.md, note-339
The quota-goblin CI pool's tokens (leo-workspace gh-app-roles push.actions_secrets CI_POOL_TOKEN_*) each
have an hour of their own, so the hand-off tries them before it waits for github.token's reset.

CI pool tokens minted in this job from the CI pool Apps (vars.CMUX_CI_POOL_APPS, secrets.CMUX_CI_POOL_KEYS):
the job no longer leans on the key home's hourly CI_POOL_TOKEN_N refresh alone (2026-12-11 01:37Z-03:50Z it
failed, every CI_POOL_TOKEN_N ran out and RC cmux-tui run 48672197751 fell back to a spent github.token).
The refreshed secrets stay behind the minted tokens as the fallback. Neither step can fail the job.
