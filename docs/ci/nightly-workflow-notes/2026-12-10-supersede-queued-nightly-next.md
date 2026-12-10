# Newest nightly-next build cancels older queued ones (2026-12-09)

Where: nightly.yml job `supersede-queued-nightly-next`.

Pushes and retry dispatches can resolve the same source while different signers are free.
Newest wins (Leo, 2026-12-09: "we can always do it if it's proven useless builds"): this nightly-next build
cancels each older nightly-next push run or loop retry that is still queued (no job started, so no runner held and
nothing signed) and whose commit this run's commit contains (GitHub compare). Proof per cancel in the log;
scripts/ci/nightly_next_supersede_queued.py. vars.NIGHTLY_NEXT_SUPERSEDE_QUEUED: off or dry.
