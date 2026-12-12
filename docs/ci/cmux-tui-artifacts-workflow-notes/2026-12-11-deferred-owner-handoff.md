Runs of this key that deferred to this one (tree-owner-wait) left a
cmux-tui-tree-deferred-<key> artifact and ended. Re-run one, a
feat-cmux-next push first, so it wins the claim and builds the key.
Each marker is used once, a deferred run is re-run at most twice, and
an owner that failed only on GitHub's rate limit or attestation hands
nothing off (scripts/ci/cmux_tui_tree_handoff.py).

HANDOFF_NEVER_SILENT: on 2026-11-13 run 43346255778 ended without its
tree while a feat-cmux-next run had deferred to it. The hand-off's
first read answered "API rate limit exceeded for installation" (the
workflow token's hourly budget was spent), the step was
continue-on-error, and the job ended green with nothing re-run: no
run built the tree. The hand-off now moves to the cmux-bot App's
token when the workflow token is rate limited, and a hand-off that
could not run fails this job in red.
A dispatch owner hands off as a push owner does: the claim elects a feat-cmux-next or main dispatch
(a manual or nightly-requested tree build) like any run, and the runs that deferred to it are re-run
only from here. 2026-11-25: owner 45636236995 (a feat-cmux-next dispatch) failed its musl
leg, this step was skipped as push-only, and nightly-next run 45640205782 stayed green and unbuilt.
