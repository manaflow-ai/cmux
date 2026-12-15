# nightly.yml republish-nightly-deltas: comments moved out of the workflow

Moved out of `.github/workflows/nightly.yml` to keep it under its size budget (tests/test_ci_workflow_file_size.py).
The job publishes already-generated deltas and appcasts on shared nightly build capacity; it does not claim a
whole Mac or invoke the signing-runner claim helper.
