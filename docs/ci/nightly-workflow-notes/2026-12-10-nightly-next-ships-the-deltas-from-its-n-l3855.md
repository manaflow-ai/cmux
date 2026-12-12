# nightly.yml: nightly-next-ships-the-deltas-from-its-n

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

nightly-next ships the deltas from its nearest earlier builds with the build itself (hq#13299).
A build tree from before it has no script: that build publishes full-only, as before.
