# 2026-12-06-pr-swift-suites

Above `swift-test-fleet` in `.github/workflows/cmux-next.yml`, beside 2026-11-29-swift-test-fleet.md.

cmux#75493 (a10c65b) changed CmuxNextBrowser and its tests. Its path route named the suites the change touches
(`swift_priority_filter`, run 47699854310), and every Swift test job skipped: `swift-test-fleet` never ran on a pull
request, and `swift-test` skips a feat-cmux-next base since 2026-11-26-mac-jobs-after-merge.md. The suites then ran
only in the tip suite after the merge.

Now a non-draft pull request into feat-cmux-next from this repository, whose path route names changed suites, runs
`swift-test-fleet` with `SWIFT_SUITES_ONLY=1`: one build-fleet step that builds the package's tests and runs only
`SWIFT_PRIORITY_FILTER`. No broad pass, no layout-reducer cargo test, no script tests and no fixed regression passes:
the tip suite after the merge keeps those. That is the cost bound of the 2026-11-26 cut (11.3k Mac minutes in 10 h
for the whole job on every head). The step goes through the controller's capacity ledger like every fleet step, so
no runner holds a Mac. A verdict of `unavailable` (queue timeout, no client) warns and passes, as on a push.

The repository variable `CI_PR_SWIFT_SUITES=0` turns the pull request path off; `CI_CMUX_NEXT_SWIFT_TEST_STEP` still
switches the post-merge path. Test: tests/test_cmux_next_tip_swift_suite.py PullRequestSwiftSuites.
