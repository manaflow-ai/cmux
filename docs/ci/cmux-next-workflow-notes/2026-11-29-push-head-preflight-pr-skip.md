# push head preflight pr skip

Moved from .github/workflows/cmux-next.yml (the workflow size guard, tests/test_ci_workflow_file_size.py).

Why: note-87. A pull request skips it (its step only asks on a feat-cmux-next push; dependents take a
pull request as current): about 7,000 PR runs a day held a runner to print current=true.
