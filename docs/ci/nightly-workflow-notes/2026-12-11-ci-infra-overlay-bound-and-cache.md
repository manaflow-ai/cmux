# nightly.yml: ci-infra-overlay-bound-and-cache

Moved from .github/workflows/nightly.yml to keep it under its size budget (tests/test_ci_workflow_file_size.py).

The bound kills the whole process group: run 48627729652's alarm killed only the git it exec'd, and the
fetch and remote-https it had started outlived the step (refuse_stray_processes.py failed the job).
One download per runner per ci-infra/stable commit, not per job (Leo: "it downloads EVEYR SINGLE TIME").
The key is the commit GitHub names for the ref (ls-remote: refs only, no objects); a frozen pin is its own key.
Only a git fetch whose checkout is that commit fills the cache, so an entry is that commit's tree. The source
stays outside the workspace: the in-tree scripts/ci is a stale copy with no nightly-steps (#79754, #79977).

## The host's git mirror answers first (2026-12-11)

Leo, 2026-12-11: "we prob want more helpers to help out and cut the unnecessary steps/unnecessary coldness too".

Every cmux CI job lays ci-infra/stable's scripts/ci over its checkout. Before this, each job asked GitHub twice
(ls-remote for the key, then a fetch on a cache miss). RC run 48747967228 attempt 2 (rc/v2.0.1) lost
resolve-nightly-cmux-tui-client, and with it the run, to that fetch: the controller's git proxy did not answer
a CONNECT, the direct fetch stalled 40 s twice, and the step hit its 3-minute bound before codeload
(20 s ls-remote + 2 x 50 s fetches + codeload's 60 s is more than 180 s). The re-run cost 10 minutes.

The Macs' glaeda-git-mirror fetches ci-infra/* every minute (glaeda PR: the mirror carries ci-infra/*).
The step now asks a ready host mirror (glaeda-verified, no repair pending) for the ref first.
A hit is the key and checks out with the mirror's objects borrowed (alternates), so the step makes no GitHub
request. The copy goes into the per-runner cache as before, so the source still stays outside the workspace.
No mirror, or a mirror without the ref: ls-remote, git fetch and codeload as before.
The mirror can trail GitHub by one pass (60 s); the next job takes the newer commit. A mirror whose last fetch
(FETCH_HEAD) is over 20 minutes old is not asked: its passes are failing, and ci-stable moves about every 15 minutes.
CI_INFRA_HOST_MIRROR names the mirror (tests; empty: none). `w` is the commit the mirror names. `bound` is
the step's one process-group timeout (perl alarm), used by ls-remote and the fetch: one copy keeps nightly.yml
under its size budget.

## nightly-handoff-gate's job limit (moved here for the size budget)

Runner setup plus the sparse checkout took 1m46s on an rc/* push (run 48768275204), so a 2-minute job limit
cancelled the whole run before the gate's own check started.
