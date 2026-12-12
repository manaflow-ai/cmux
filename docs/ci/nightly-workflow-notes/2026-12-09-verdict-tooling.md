# nightly.yml: verdict-tooling

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `nightly-next-hedge-verdict`, before `- *checkout-publication-tooling-a`.

The verdict script is publication tooling at the workflow commit, never the build tree (test_nightly_cmux_tui_resolve).
