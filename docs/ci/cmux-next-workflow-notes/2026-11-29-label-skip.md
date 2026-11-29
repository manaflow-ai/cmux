# label skip

Moved from .github/workflows/cmux-next.yml (the workflow size guard, tests/test_ci_workflow_file_size.py), above `if: ${{ !(github.event_name == 'pull_request' && github.event.pull_request.base.ref == 'feat-cmux-ne`.

A foreign label event skips it (its dependents test `!= 'false'`, so a skip reads as run).
