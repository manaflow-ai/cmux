# 2026-12-06-pr-swift-suites

Above `swift-test-fleet` in `.github/workflows/cmux-next.yml`, beside 2026-11-29-swift-test-fleet.md.

cmux#75493 (a10c65b) changed CmuxNextBrowser and its tests. Its path route named the suites the change touches
(`swift_priority_filter`, run 47699854310), and every Swift test job skipped: `swift-test-fleet` never ran on a pull
request, and `swift-test` skips a feat-cmux-next base since 2026-11-26-mac-jobs-after-merge.md. The suites then ran
only in the tip suite after the merge.

Now a non-draft pull request into feat-cmux-next from this repository, or a draft on its explicit `full-ci`
label event, whose path route names changed suites, runs
`swift-test-fleet` with `SWIFT_SUITES_ONLY=1`: one build-fleet step that builds the package's tests and runs only
`SWIFT_PRIORITY_FILTER`. No broad pass, no layout-reducer cargo test, no script tests and no fixed regression passes:
the tip suite after the merge keeps those, and so does any suite that runs in a process of its own there
(CloudBringBack, the commit-boundary audit, the main-thread-heavy suites). It tests the pull request's head commit,
not the merge ref, which moves with the base. A filter past the fleet's 1024-byte env limit keeps the suites that fit
and names the rest. A verdict of `unavailable` warns that no suite ran and passes.

The repository variable `CI_PR_SWIFT_SUITES=0` turns the pull request path off; `CI_CMUX_NEXT_SWIFT_TEST_STEP` still
switches the post-merge path. Test: tests/test_cmux_next_pr_swift_suites.py PullRequestSwiftSuites.

## 2026-12-14: the suites that use what changed

The shard named only the suites called after a changed file (`FooTests` for `Foo.swift`). A product change that
broke a suite named otherwise merged green and the tip found it: cmux#77305 changed `UpdaterService`, and the
UpdateClick suites, which reach it only through `typealias Base = UpdateStagedYieldsToNewerTests` and its Harness,
went red on the tip on 12-08 with about 130 other tests. A product file with no suite of its name ran no Swift suite
on its pull request, and a diff naming more than 40 suites got no shard at all. Leo, 2026-12-14: "we canT ALWAYS BE
ENCOUNTERING REDS IN THE FIRST PLACE".

Now `scripts/ci/swift_dependent_suites.py` (called by the router, which R6 keeps from growing) adds, after the
changed suites, the suites of the selected test targets (the SwiftPM dependents of the changed targets) whose files
call a member a changed Swift file declares that few test files call, or name a top-level type it declares, or
extends when the package declares it, and then, one hop, the suites that name a type one of those files declares (a
shared harness). Direct users that name more changed types come first. The shard keeps at most 40 suites and 1000
bytes of filter, the changed suites first, and the route's reasons name the suites left out. The tip suite still
runs everything. Test: tests/test_cmux_next_route.py DependentSuites.

## 2026-12-25: the job had never run

The job's `if:` read `swift`, and the router's last blocks (the cheap tier, and the PR fast tier of cmux#54763) write
`swift=false` on every pull request into feat-cmux-next without `full-ci`, so it was skipped every time from the day it
landed. The router's log still printed `swift=true` and the suites, and the test gave the job `swift: "true"` itself.
Now the router writes `swift_suites=true` at the head handed to land (`ready-to-land`) when its own route said Swift,
and the job reads that as well. `swift` stays false for the Mac jobs. Other heads keep skipping the suites: a build of
the package's tests per push is more than the fleet has. The switch is unchanged (`CI_PR_SWIFT_SUITES=0`).
Test: tests/test_cmux_next_pr_swift_suites.py test_the_routers_own_outputs_schedule_the_land_heads_suites.
