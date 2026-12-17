# nightly.yml, job `nightly-next-one`: note moved out of the workflow

This note sat above the step "Finish the bundle size budget before the stray-process check" in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

The size budget is advisory and runs beside the smoke; the stray-process fence below refuses any helper still
running (runs 49006096952, 49012428062: the previous-DMG curl was still going, 5 processes). Join it here (bounded)
and stop it on overrun; its red still shows in "Bundle size budget" after the feed.

Test: tests/test_nightly_helpers_joined_before_stray_fence.py. Earlier note: [2026-12-13-nightly-next-one-l7510.md](2026-12-13-nightly-next-one-l7510.md).
