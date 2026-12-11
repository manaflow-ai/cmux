# nightly.yml: refuse-corrupt-runner-workspace

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

A reused workspace whose .git lost its tree or index fails here, by name, before any scripts/ci step: on
one signer Mac (2026-12-10 01:58Z-05:04Z) ten runs went on past such a workspace and failed at every scripts/ci step
with "No such file or directory". cmux-infra's nightly_next_signer_pick.py reads this step's failure by its
name and keeps the next nightly off that host for an hour (CORRUPT_WORKSPACE_STEP; keep the name in step).
