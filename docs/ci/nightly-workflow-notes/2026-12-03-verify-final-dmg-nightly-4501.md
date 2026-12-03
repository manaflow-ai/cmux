# nightly.yml: job `verify-final-dmg-nightly`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

The same DMG in a VM of each supported macOS (14, 15, 26, 27): a fail holds the build; a host without
the VM images checks nothing and holds nothing (scripts/ci/nightly-steps/macos-matrix-gate.sh).
