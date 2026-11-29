# inline step

Moved from .github/workflows/cmux-next.yml (the workflow size guard, tests/test_ci_workflow_file_size.py), above `if grep -qs merge-live-base scripts/ci/compile_preflight.py; then`.

An inline step, not a local action: a stale merge commit may predate both.
