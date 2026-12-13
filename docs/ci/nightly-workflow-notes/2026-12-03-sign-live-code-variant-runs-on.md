# runs-on

Where: nightly.yml, job `sign-live-code-variant`, its `runs-on`. Moved out of the workflow on 2026-12-03 to keep it under its file size margin (tests/test_ci_workflow_file_size.py).

Any idle signer, not the build's pin: this job reads only its artifact and the published app, so it never
waits on the build's Mac (run 46492724964 held one signer 2 h while the other's runners sat idle, 2026-11-30).
