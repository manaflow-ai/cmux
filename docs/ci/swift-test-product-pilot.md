# NEXT selected Swift test-product pilot

The changed-suite fleet lane builds the entire package with `swift build --build-tests` and then filters execution. The pilot makes an explicit SwiftPM test-target selection possible without altering the normal manifest or any production target declarations. This is opt-in for measurement; existing CI continues to use the full manifest.

From `Packages/macOS/CmuxNext` on a fleet checkout with the usual dependencies, SDK, bundles and resources prepared, compare:

```bash
full=$(mktemp -d)
selected=$(mktemp -d)
env -u CMUX_SWIFTPM_TEST_TARGETS swift build --scratch-path "$full" --build-tests
env -u CMUX_SWIFTPM_TEST_TARGETS swift test --scratch-path "$full" --skip-build --filter CmuxNextAgentPanePlacementTests
CMUX_SWIFTPM_TEST_TARGETS=CmuxNextAgentPanePlacementTests swift build --scratch-path "$selected" --product CmuxNextPackageTests
CMUX_SWIFTPM_TEST_TARGETS=CmuxNextAgentPanePlacementTests swift test --scratch-path "$selected" --skip-build --test-product CmuxNextPackageTests --filter CmuxNextAgentPanePlacementTests
```

Use a separate scratch directory for the first comparison; repeat warm unchanged and one-file edits in each. Keep the same toolchain and build flags. Use an exact suite filter appropriate to the selected target and check discovery and actual execution, including skipped and failed cases. Repeat with multiple comma-separated target names, a medium-sized target, and the app test target. If the toolchain cannot build the named test product or a selected target is invalid, report the failure; a regular full-suite run is a separate fallback. A selected run is not a broad-suite receipt. Delete the scratch directories after retaining the results.

Record build wall time, test execution time, peak RSS, compiled modules, link time, artifact size and the cost of maintaining separate caches. Compare discovery inventories and test identities with the full run. Preserve all generated graph targets by clearing the experimental selector before the canonical dump. Confirm empty, unknown, repeated and trailing-comma names fail; confirm the Linux shape accepts only its own declared test targets. The default manifest keeps every test target.

Swift 6.2.1 Linux fixture evidence: an ordinary filtered run built both test modules; a reduced test manifest plus an explicit named product built only the requested test and its dependency even while the unrelated test source contained a compile error. The selected test ran. This establishes the mechanism on a small fixture, not production Mac performance or coverage. Native fleet measurements and actual manifest parity are still required before routing CI automatically.
