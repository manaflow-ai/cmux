# nightly.yml: mac-source-from-local-mirror

Leo, 2026-12-09: "it's all just too slow. you should just keep building and verifying on [the build Mac]. stop
uploading/downloading from github all the time".

On an owned Mac the fleet git shim serves actions/checkout from /Users/Shared/cmux-build-fleet/git/cmux.git.
When the verified, non-repairing mirror holds the resolved build commit, the step "Use the host's git mirror when it
holds the build commit" (just before the download, in each job that has one) writes CMUX_SRC_LOCAL=1, and
"Download the build source" is skipped. The probe checks the build SHA rather than the workflow SHA, which can differ
on RC and replay jobs. It disables lazy fetching and network protocols, resets stale local-hit flags, and retains the
existing artifact/checkout recovery on a miss or a mirror repair.

Measured on nightly 48480828322 (2026-12-10): the download timed out at its 5 min bound in the signer (both
attempts) and in the signed-app verifier, and each job then checked out from the
local mirror in 20-29 s. Linux runners and Macs whose mirror lacks the commit keep the pack (11-41 s).

The probe is its own step rather than part of the token step: the token step runs in every Mac job, most of which do
not need resolve-nightly-cmux-tui-client, so its build SHA cannot be read there (workflow lint, run 48881228545).
