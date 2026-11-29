# cmux-next.yml: job `generated-files`: runner slot

Moved out of `.github/workflows/cmux-next.yml` to keep it under GitHub's workflow file size limit (`tests/test_ci_workflow_file_size.py`); the workflow keeps a `# Why:` line where it stood.

Runner slot (RFD 0030, Leo 2026-11-29: "WHY THE FUCK ARE SINGLE FUCKING LABEL SINGLE FUCKING RUNNERS TAKING OVER
ENTIRE FUCKING MACHINES"): with CI_GENERATED_FILES_SLOT set to a slot label (cmuxterm-hq
build-fleet/runner-slots, installed --target-os macos --job-cpu 6, measured p90 5.57 cores), the job's GitHub
runner is a slot on a Linux controller host and its steps run on a Mac the controller grants, booked at 6 cores
in that Mac's ledger beside its other steps; no Mac holds a runner for it. The slot needs a job container to
route steps (the image is never pulled: the granted Mac is the container). Unset: the placement below, as
before. A fork's pull request never takes a slot.
