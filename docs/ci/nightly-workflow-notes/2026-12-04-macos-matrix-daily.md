# macOS VM matrix: once a day, not every nightly run (2026-12-04)

Where: nightly.yml jobs `macos-matrix-due` and `macos-matrix-nightly`; nightly-next-one's await step;
`scripts/ci/macos_matrix_gate.py due` and `await-job --daily`.

Leo: "yo for the lawrence vm utm thing for nightly / we can just put those like in daily or so instead of e ery
nightly run".

- `macos-matrix-due` (a light runner, 5 minutes) lists today's nightly.yml runs (since 00:00Z) and their latest jobs.
  The matrix is due unless another run today has a `macos-matrix-nightly` running or finished with success or
  failure; a cancelled or skipped one does not count, so a day whose first try was cancelled still gets its check.
- `macos-matrix-nightly` runs when `due != 'false'`. An unreadable API makes it not due unless
  `vars.MACOS_MATRIX_BLOCKS` is set.
- `vars.MACOS_MATRIX_EVERY_RUN` (any value) makes every run due, as before.
- In the one-job path, signing waits for the verdict only with `vars.MACOS_MATRIX_BLOCKS` (cmux#73956).
  In that mode, `--daily` accepts a skip when the matrix was not due, and VM legs can stop when signing ends.
  Advisory VM legs continue after signing ends and report their own verdicts.

Tests: tests/test_ci_macos_matrix_gate.py `DailyMatrix`.
