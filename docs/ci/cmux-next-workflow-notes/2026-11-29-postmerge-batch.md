# cmux-next.yml: job `postmerge-batch`

Moved out of `.github/workflows/cmux-next.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

CI_POSTMERGE_BATCH (cmuxterm-hq RFD 0200's post-merge row, hq#40428; on here unless the repo variable is 'off', Leo
2026-11-22: "running fuller suites in batches every now and then"; the machine channel's gate stays opt-in, 'on'):
the feat-cmux-next push's heavy jobs run on the first push of each CI_POSTMERGE_BATCH_MINUTES window (default
30, tools/postmerge_batch_shadow.py's EVERY_MIN), covering every merge since the last tip that ran; base-red-watch
bisects a red over that range (base-coalesce.yml). A coalesced push reads as superseded (push-head-preflight
current=false), the state every push already takes when a newer one lands. 'off': this job is skipped, its
output is empty and push-head-preflight answers as before.

Push-only consumers of the batch decision, including `web-bundles`, declare `push-head-preflight` in `needs` and gate
their non-pull-request path on `needs.push-head-preflight.outputs.current == 'true'`. The regression detector is
`tests/test_base_coalesce_direct_push.py::DirectPushDetection.test_web_bundles_skip_a_non_current_push`.
