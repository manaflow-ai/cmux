# runs-on

Where: nightly.yml, job `nightly-next-prebuild`, its `runs-on`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

The if above runs it only on a pick's guest pin; the label alone is the same owned compile-guest pool, never a
shared or hosted runner, so an empty output cannot route it anywhere else (nightly-next-one reads its pin so too).
