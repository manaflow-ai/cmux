# nightly.yml: job `sign-live-code-variant`

Moved out of `.github/workflows/nightly.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Any idle signer, not the build's pin: this job reads only its artifact and the published app, so it never
waits on the build's Mac (run 46492724964 held one signer 2 h while the other's runners sat idle, 2026-11-30).
