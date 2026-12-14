# nightly.yml, job `nightly-next-one`: the bundle size report runs even when a newer push waits

The report skipped on `NEWER_PUSH_WAITING`. On a busy train a newer nightly-next push is waiting at nearly
every publish, so no published Nightly was measured: runs 49051095633 ("Train goes on ... its package, deltas and
size report skip"), 49060445103, 49062023383, 49063171546 and 49064146803 all skipped step "Bundle size budget",
and NOW's `next_app_installed_mb` (goal bundle-size-falls) stayed at its last reading for days.

The step is bounded (`timeout-minutes: 5`, continue-on-error) and its median is 68 s
(scripts/ci/nightly_timing_history.json), paid once per published build, not per push. The package step keeps
its `NEWER_PUSH_WAITING` skip; the finisher run builds the package for a build that skipped it.
