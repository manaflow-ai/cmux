# nightly.yml, job `nightly-next-one`: note moved out of the workflow

This note sat above `- name: Finish the bundle size budget before the stray-process check` in `.github/workflows/nightly.yml` (moved 2026-12-13 to keep the file under the 480,000-byte guard, tests/test_ci_workflow_file_size.py).

The size budget is advisory and runs beside the smoke; the stray-process refusal below counts a still-running
helper as a leftover and failed the job (run 49006096952 on a fleet Mac: the previous-DMG download was slow,
smoke cannot-run, then 5 processes of size-budget refused). Join it (bounded), stop it if it overruns.

Run 49012428062 also left a previous-DMG download running. The Bundle size budget step still reports
the result after publication. `tests/test_nightly_helpers_joined_before_stray_fence.py` exercises the ordering.
