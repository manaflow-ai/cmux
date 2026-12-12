# nightly.yml: publish-nightly-tooling-before-select

publish-nightly cleans its owned-Mac workdir (`*clean-owned-workdir`), and the glaeda runner hook can reset a
workspace too, so nothing from an earlier job is on disk when the job starts. "Select the build to publish"
runs `.publish-tooling/scripts/ci/nightly-steps/publish-select-build.sh`, and it ran before any checkout: on an
owned Mac it would exit 127, the same class as nightly-next-one's early claim (#79019, run 48451980253 and
job 148891249476: `scripts/ci/signing-runner-claim.sh: No such file or directory`, then every always() step
after it). The job now gives git its token and checks out the publication tooling before the Select step.

Detector: tests/test_nightly_workflow_scripts_before_checkout.py fails on any job step that runs a repo
script (scripts/ci, .publish-tooling, $PUBLISH_TOOLING) before the job's first checkout, unless the step
tests for the file first.
