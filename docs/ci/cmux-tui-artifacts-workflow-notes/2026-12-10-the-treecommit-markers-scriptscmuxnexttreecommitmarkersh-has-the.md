cmux-tui-artifacts.yml: 2026-12-10-the-treecommit-markers-scriptscmuxnexttreecommitmarkersh-has-the

Moved from the workflow to keep it under GitHub's file size limit.

The tree-commit markers (scripts/cmux-next/tree-commit-marker.sh has the
contract): cmux-tui/tree-commits/<sha>.json for each first-parent commit in
the last 40 of this run's commit whose tree is published and verified.
Main's promote guard and request-nightly-next.sh require one, so main never
needs the tree key; reading it is a CDN GET, no API call. Write-once. A
dispatch on feat-cmux-next (request-nightly-next.sh's backfill) runs it too.
It also walks the last 40 from the branch tip as it is now: newer commits
that share a tree this run published late (a takeover after the owner's
publish failed) ran this job before the tree existed, so only this run can
mark them without a backfill (2026-10-28: a P0 fix's promote waited on it).
It follows the publish, not the daemon tests (2026-10-28): run 40651931144
published its tree, its daemon tests failed fetching Zig packages, and no
commit was marked for hours. Leo, 2026-10-23: "we want no smoke tests". It
runs when this run published the tree or did not try to (a tree already
published, or one another run owns); the script verifies each tree itself
(tree-commit-marker.sh tree-ready), so it never marks an unpublished one.
A nightly-next push marks too: the nightly pushes its build commit there, and that run
builds and publishes the tree while the commit's own feat-cmux-next push run coalesced into
it. Marked only by the next feat-cmux-next push, run 45987983838 (946de8ba, 2026-11-27)
waited 17.9 min in "Wait for the build commit's tree-commit marker" after its tree published.
