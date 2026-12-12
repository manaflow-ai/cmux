cmux-tui-artifacts.yml: 2026-12-10-one-group-per-featcmuxnext-or-nightlynext

Moved from the workflow to keep it under GitHub's file size limit.

One group per feat-cmux-next or nightly-next push (cx-73f2), per other
pushed branch, and per commit for a manual dispatch. Pin refs are refused before preflight.
cancel-in-progress stays false: a started run is never cancelled, so no
publish of immutable objects stops mid-upload. Only the build job of a
branch push cancels an older push's build (BRANCH_BUILD_SUPERSEDED, build).
feat-cmux-next pushes do not share a workflow group (the group cannot read
the tree key, which a job computes): GitHub replaces the pending run of a
group with the newer one, and that dropped every intermediate merge train
tip (3db7b6626864, nxdog88-v1, 2026-10-10: cancelled while pending, its
tree never published, and the app could not install cmux-tui on an SSH
host). Every dev and dogfood build of a feat-cmux-next tip needs its tree.
The shared group came from #18175's 67-run queue on 2026-10-07, when the
macOS targets built on macOS; they now build on Linux
(scripts/ci/cmux-tui-darwin-builder), and a run whose key is published
stops after the 3 min tree-preflight. Same-key pushes share one build
through the owner election, not a key concurrency group (a key group
replaced pending builds; see the build job).
nightly-next pushes get the same per-commit group: every nightly build waits
(await-tree-client.sh, 45 min) for its own commit's tree. In a shared
branch group, run 44154640719 queued on a dead Linux pool held the group for
8 hours, the newer commits' runs stayed pending, and every nightly in that
window failed at "Bundle the cmux-tui client" (#45792).
Its group is its own, not feat-cmux-next's push group for the same commit: in one
shared push-<sha> group, nightly-next run 44410790075 sat pending behind feat-cmux-next
run 44404420100, whose preflight never got a runner, until nightly 44410790376 timed out
(2026-11-18). The same-key owner claim keeps the two runs from building the tree twice.
cmux-tui-tree-request.yml republishes a commit's tree on demand.
