# nightly-next-prebuild asks the gate again before the cmux-tui tree wait

Run 48351372508 (e616fae8, 2026-12-09): nightly-next-prebuild started at 16:47:43Z, passed its gate at 16:48:43Z
and compiled until 17:05:37Z. nightly-next-one's "Take the prebuilt app" step ended at 16:50:44Z without a hit, so
it compiled the app itself. The prebuild then spent 27 min in "Bundle the cmux-tui client" waiting on tree
05d93555, which never published, and GitHub cancelled the job at its 45 min `timeout-minutes` (17:32:56Z). No
agent and no concurrency group cancelled it. Its archive could not have been used.

The gate (`scripts/ci/nightly-steps/prebuild-gate.sh`, `nightly_prebuild.py gate`) now runs a second time, right
before the bundle step. When nightly-next-one has already passed its take step, it sets `LEFT_SLOT=1`, which
skips the bundle, pack and upload steps. The guest runner is then freed, instead of waiting up to 30 min on a
tree for an archive nobody reads. The 45 min limit stays as it is: an unused prebuild never reaches the wait, and
a prebuild that is still wanted fits (compile 15-18 min plus the tree wait, which nightly-next-one also bounds
at 25 min).

Detector: `tests/test_nightly_prebuild_regate.py`.
