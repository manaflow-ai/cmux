The run's large build outputs (cmux-tui-<target> 112-193 MB,
cmux-tui-dsyms-<target> 290-330 MB) are read only by this run's own jobs (publish, publish-tree,
the machine channel points, darwin-fallback-plan, sentry-dsyms), and
GitHub keeps an artifact at least a day. On 2026-11-14 about 56 builds an
hour held about 2.2 TB of the org's Actions storage that way and filled
the quota (cmuxterm-hq docs/handbook/artifact-quota-fills-on-the-unguarded-branch.md).
This last job deletes them once every job has ended without a failure or
cancel: a run with any red job keeps them for its re-run (cmux-tui-artifacts-retry.yml
re-runs failed jobs, which may download them again). The relay binaries
(1-4 MB) and every marker artifact other runs read stay.
The cmux-bot App's token, not the workflow token: about 6 calls a run,
300 an hour, must not spend the 1,000-an-hour budget every workflow shares.
