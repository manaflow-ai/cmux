# nightly.yml: warm-checkout-script

Moved from .github/workflows/nightly.yml to keep it under GitHub's workflow file size limit.
Where: job `build-nightly-app`, before `- *ci-infra-scripts`.

The warm checkout's script (scripts/ci/nightly-steps/warm-checkout.sh) at the workflow commit, from the host's mirror first.
