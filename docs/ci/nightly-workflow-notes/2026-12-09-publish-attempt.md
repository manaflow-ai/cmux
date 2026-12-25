# nightly.yml: publish-attempt

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `publish-nightly-next-github`, before `name: nightly-next-github-${{ needs.published-build.outputs.source_run || github.run_id }}`.

The publishing job's attempt, not this one's: run 47336874707 attempt 3 reran only the tail and found no -3 feed.
