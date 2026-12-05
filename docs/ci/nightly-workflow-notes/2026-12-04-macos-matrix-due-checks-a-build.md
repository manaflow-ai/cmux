# macOS VM matrix: a gate run that checked nothing does not use up the day (2026-12-04)

Where: `scripts/ci/macos_matrix_gate.py` `matrix_ran` (the `due` command of nightly.yml `macos-matrix-due`).

On 2026-12-04, nightly run 47262057604's `macos-matrix-nightly` ended in success with "nothing to check"
(nightly-next-one handed over no DMG). `due` counted every success as "the matrix ran today", so each later run
of the day was `not-due`, and no nightly-next build was checked on any macOS that day.

- A success now counts only when its "macOS matrix passed" step succeeded (the aggregator's marker step, run only
  for verdict `pass`). A failure or a running job still counts, as before.
- A job record without steps (an older API reply) still counts its success, as before.

Tests: tests/test_ci_macos_matrix_gate.py `DailyMatrix.test_a_success_that_checked_nothing_does_not_count` and
`test_the_marker_step_name_is_the_workflow_s`.
