cmux-tui-artifacts.yml: 2026-12-10-a-superseded-lanebranch-push-stops-here

Moved from the workflow to keep it under GitHub's file size limit.

A superseded lane-branch push stops here, before it takes a preflight-sized runner.
On 2026-11-18 at 06:35Z 418 runs of this workflow sat queued, the oldest since
11-17 22:00Z, each waiting for a Blacksmith Linux runner only to run tree-preflight.
164 of them (39%) were already superseded: 77 at a branch head that had moved, 62 of
a deleted branch, 25 at a head no open pull request had. tree-preflight's own stale
step found that only after its runner came. The same check runs here first, on the
one-minute control pool (RUNNER_POOLS.linux_2: the 2 vCPU size started its jobs in a
median 23 s while GitHub-hosted Ubuntu waited a median 3 h, scripts/ci/linux_pool_spill.py);
it reads branch heads over git and holds no secret. Trunk and integration pushes (but
feat-cmux-next-*, for the branch-inputs step), which the check never supersedes, skip this job and go straight to tree-preflight. A failed
or slow gate answers "not superseded": tree-preflight then runs and checks again.
UNASKED_PUSH_NO_RUNNER (GitHub Zero phase 0, 2026-12-04): a branch push nobody asked to build takes no runner at
all. With CMUX_TUI_BRANCH_ON_REQUEST on (the default), cmux_tui_superseded_push.py keeps an ordinary branch's push
only for the trailer Cmux-Daemon-Tests: run or an earlier cmux-next dispatch of the same commit; every other push
answered stale on this gate's runner and the run ended; most runs of this workflow were only that gate. The
trailer is in the push event, so the decision
moves into `if:` here and in tree-preflight: such a run is created with every job skipped. A re-run (attempt > 1),
a feat-cmux-next-* integration push, the trailer, or vars.CMUX_TUI_BRANCH_ON_REQUEST = '0' still take the gate as
before; a cmux-next dispatch made before the push no longer keeps it (dispatch this workflow on the branch, or
add the trailer). Leo, 2026-12-04: "make sure it runs on our scheduler, which has far more capabilities than
github actions". Undo: vars.CMUX_TUI_UNASKED_PUSH_NO_RUNNER = '0'. (tests/test_cmux_tui_superseded_gate.py)
