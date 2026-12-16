# Nightly tooling-skew: runner-preflight checks the commit's scripts/ci first

Leo, 2026-12-15: "maybe preempt some other fialure modes too ... accelerate our checks to fail fast and loud".

Every nightly job runs the scripts/ci checked in at the workflow commit (`.publish-tooling` at `github.sha`), but
pull-request CI lays ci-stable's scripts/ci over the checkout, so a nightly.yml line could call a script or a
subcommand its own commit lacked and still pass. On 2026-12-12 (14:45-21:29Z) eight NEXT nightlies built for about
50 minutes and then died in nightly-next-one on `macos_matrix_gate.py artifact-consumer-skipped` ("invalid choice"):
the workflow called it and the checked-in script did not have it until cmux#83209.

runner-preflight now runs `.github/scripts/nightly/tooling_skew.py` against the workflow commit in the host's git
mirror (no network, about 4 s) before anything else reads scripts/ci. Each gap prints
`::error title=nightly tooling-skew::<file:line> runs <path> [<subcommand>] ...` and fails the run in its first
minute. `tests/test_nightly_tooling_skew.py` (ci-guards, group ci) runs the same detector on every pull request against
the checked-in tree (git HEAD), so the change that adds such a call goes red. A call the tree may lack on purpose sits
behind `[ -f PATH ]` naming the same path.
