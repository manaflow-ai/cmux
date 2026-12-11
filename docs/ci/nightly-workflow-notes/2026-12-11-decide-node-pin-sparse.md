# nightly.yml: decide's sparse checkout includes the Node pin script

The nightly-next `decide` job checks out a sparse set of helpers and then runs
`scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh`. Runs 48688510594 and
48687136422 omitted that script from the sparse list, so the step exited 127 before
the build could be scheduled. The sparse list now includes the script beside the
other decision helpers.

Detector: `tests/test_nightly_workflow_scripts_before_checkout.py` reads the
`decide` job's sparse list and asserts that the invoked Node pin script is present.
