cmux-tui-artifacts.yml: 2026-12-10-runtocompletion-a-featcmuxnext-pushs-build-has

Moved from the workflow to keep it under GitHub's file size limit.

RUN_TO_COMPLETION: a feat-cmux-next push's build has a group of its own (it shared feat-push, where a newer
push replaced the pending build, a cancelled build). One build runs at a time through the queue (coalesce,
until_done) instead, and next-feat-build builds the head after it.
One group per run (cx-73f2). With one group per tree key (7eb3671d1832)
GitHub kept one running and one pending build per key and replaced the
pending one with each newer same-key build: on 2026-10-11 the pending
builds of runs 38126073200 (358d010c4e8f) and 38126198087, whose daemon
tests passed, were cancelled at 08:50:25 and 08:53:06, and run
38126360971, whose daemon tests failed, was kept. A replaced build is a
lost publish. Same-key dedupe is the owner election (tree-preflight,
tree-owner-wait).

BRANCH_BUILD_SUPERSEDED: a push to any other branch (the push-gate's
branches: not main, feat-cmux-next, nightly-next, release-next,
feat-cmux-next-*, next-batch/*, rc/* or a pin) shares one build group per
branch, and a newer push's build cancels the older push's running build.
Only the build: it writes nothing to R2 (publish and publish-tree, which
write the write-once prefixes, keep their per-run groups, so no upload
stops halfway), and the cancelled run's notify-unpublished-tree hands the
key to a run that deferred to it. A newer push with the same tree key
defers to the older run in tree-owner-wait and never reaches this group,
so that build keeps running. On 2026-11-13..19 the builds of these
branches ran 622 min/day after their branch had a newer push. Undo: set
cancel-in-progress back to false.
A dispatch on such a branch shares the same group (DISPATCH_SUPERSEDED):
since #53129 a pull request head's tree is built by the hot verify rust
look's dispatch, not its push, and on 2026-11-24 05:10-10:00Z 5,991 of
the 12,606 runner-min of those dispatch runs went to a head its branch
had already moved past (a newer head's dispatch on the same branch). The
look of an older head is stale anyway: the newer head gets its own look.
