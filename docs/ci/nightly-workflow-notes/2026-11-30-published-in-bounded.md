# nightly.yml published-in: the PR comments are bounded and off the shared token

Leo, 2026-11-30: "why arent things simply publishing". Tail run 46363374454 (NIGHTLY 4635901076201) held its
"Finish a published nightly-next build" run open 42 min for 40 PR comments: the first write got a primary 403 on
`github.token` (the repository's shared hourly budget, which every workflow drains) at 06:20:06Z, and
gh_budget_wait.sh slept to the reset. The writes themselves take about 5 min.

Now:
- Writes go on the cmux-bot App's token (its own budget; `cmux-bot[bot]` is in `pr_status.BOTS`, so its status
  comments are the same comment). `github.token` is only the spare a refusal moves to.
- `GH_BUDGET_WAIT_MAX_SECONDS=60` (set in `scripts/ci/nightly-steps/published-in-comment-prs.sh`): a refusal on both never sleeps to an hourly reset.
- `COMMENT_BUDGET_SECONDS=480` (`published_in_comments.py --budget`): past it no new PR is started; the run
  names the PRs left. `timeout-minutes: 12` backs it. The step stays `continue-on-error` and after publication,
  so a comment never fails or holds a build.
