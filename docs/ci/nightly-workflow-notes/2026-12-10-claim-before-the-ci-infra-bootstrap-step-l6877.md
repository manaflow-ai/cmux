# nightly.yml: claim-before-the-ci-infra-bootstrap-step

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.

Claim before the CI-infra bootstrap steps can reach any secret-backed action. On an owned Mac no checkout has
run yet (Checkout build ref above is GitHub-hosted only), so the script may not be on disk: the claim gate
(step 1) already held the signing slot, and the publication-tooling claim below runs the script itself.
2026-12-10 run 48451980253: `bash scripts/ci/signing-runner-claim.sh` exited 127 here on an owned Mac.
