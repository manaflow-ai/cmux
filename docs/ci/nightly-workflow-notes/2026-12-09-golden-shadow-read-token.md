# nightly.yml: 2026-12-09-golden-shadow-read-token

Moved from the workflow to keep it under GitHub's file size limit.

The golden shadow below reads GitHub (a run list and an artifact download) on the cmux-bot App's own hourly
budget first: the repository's GITHUB_TOKEN hour runs dry on busy days. Minted before the Release build so
nothing stands between that build and the helper bundle step (tests/test_nightly_helpers_beside_release_build.py).
