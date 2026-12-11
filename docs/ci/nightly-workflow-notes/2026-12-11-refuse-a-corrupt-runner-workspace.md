# nightly.yml: Refuse a corrupt runner workspace

A reused workspace whose .git lost its tree or index fails here, by name, before any scripts/ci step: on one
signer Mac (2026-12-10 01:58Z-05:04Z) ten runs went on past such a workspace and failed at every scripts/ci step
with "No such file or directory". cmux-infra's nightly_next_signer_pick.py reads this step's failure by its name
and keeps the next nightly off that host for an hour (CORRUPT_WORKSPACE_STEP; keep the name in the step).

2026-12-11: a workspace with HEAD's objects but no .git/index and no working files is what a runner job-started
hook leaves on purpose, leaving the rebuild to the checkout. Two signer runs in a row stopped here on it, so no
nightly-next build reached signing. The step now writes HEAD's tree and index back from the local objects
(`git read-tree HEAD && git checkout-index -a -f`) and fails only when that cannot be done. Missing objects and a
missing scripts/ci stay refusals.
Test: tests/test_nightly_corrupt_workspace_check.py.
