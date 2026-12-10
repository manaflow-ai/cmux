# nightly.yml: fixit-revert

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `early-nightly-webviews`, before `fixit_nofix: ${{ steps.fixit-nofix.outputs.nofix }}`.

fixit-compile found no machine fix for the type check: the fixit-handoff job dispatches its revert on this commit.
