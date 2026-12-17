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
