# macOS matrix leg: phase bounds and timeout

Where: nightly.yml, the macOS matrix leg's `timeout-minutes: 90`.

Each phase of the gate is bounded to about 20 min (NIGHTLY_MATRIX_* below); the step's 80 min is their sum, and past it the leg reports "hung at <phase>" (Leo, 2026-12-06, paraphrased: look into each individual job, not only the overall run).
