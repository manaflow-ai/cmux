# nightly.yml: mirror-alternate

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `resolve-nightly-cmux-tui-client`, before `- &drop-mirror-borrowing-git-store`.

A workspace that borrowed the mirror leaves no alternate behind: the next job on this runner checks out fresh.
