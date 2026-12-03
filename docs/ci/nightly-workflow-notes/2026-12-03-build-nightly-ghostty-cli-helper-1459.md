# nightly.yml: job `build-nightly-ghostty-cli-helper`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The verified, patched Zig install itself, at its version-pinned path: a warm Mac reuses it with no
download or extraction (install-zig-ci.sh ZIG_KEEP_DIR; 2.6 min cold in run 45562645699).
