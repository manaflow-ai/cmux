# cmux-next.yml: step "Pack the workspace delta"

Moved out of `.github/workflows/cmux-next.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

What this push built on top of the dependency entry, packed (hard links) before the strip below removes it.
