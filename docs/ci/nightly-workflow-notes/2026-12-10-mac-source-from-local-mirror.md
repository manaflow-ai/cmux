# nightly.yml: mac-source-from-local-mirror

Leo, 2026-12-09: "it's all just too slow. you should just keep building and verifying on [the build Mac]. stop
uploading/downloading from github all the time".

On an owned Mac the fleet git shim serves actions/checkout from /Users/Shared/cmux-build-fleet/git/cmux.git.
When that mirror already holds the run's commit, the "Github token for git" step (the first step of every
Mac job) writes CMUX_SRC_LOCAL=1, and "Download the build source" is skipped: the checkout reads the local
mirror instead of a 369 MB artifact from GitHub's artifact store.

Measured on nightly 48480828322 (2026-12-10): the download timed out at its 5 min bound in the signer (both
attempts) and in the signed-app verifier, and each job then checked out from the
local mirror in 20-29 s. Linux runners and Macs whose mirror lacks the commit keep the pack (11-41 s).

Removed 2026-12-15: the check tested GITHUB_SHA (the workflow commit), not the build SHA, and when it hit it
also switched off "Check out the build source from the host's git mirror" (#75080, see
2026-12-05-nightly-source-from-the-host-mirror.md), which reads the mirror at the resolved build SHA. That
step now serves the local-mirror path on every Mac job; the pack and actions/checkout remain its fallbacks.
