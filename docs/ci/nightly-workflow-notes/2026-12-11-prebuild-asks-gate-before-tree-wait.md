# nightly.yml: prebuild-asks-gate-before-tree-wait

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

Ask again before the tree wait: nightly-next-one may have stopped waiting for this prebuild while it
compiled. Run 48351372508 (2026-12-09): its take step gave up at 16:50:44Z, the prebuild still waited
on the cmux-tui tree from 17:05:50Z and was cut by its 45 min limit at 17:32:56Z.
