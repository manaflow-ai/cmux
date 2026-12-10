# nightly.yml: matrix-leg-timeout

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `macos-matrix-vm`, before `timeout-minutes: 90`.

Each phase of the gate is bounded to about 20 min (NIGHTLY_MATRIX_* below); the step's 80 min is their sum, and
past it the leg reports "hung at <phase>" (Leo, 2026-12-06, paraphrased:
look inside each individual job, not only at the run's result).
