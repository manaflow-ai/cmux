# Accessibility-tree retrieval benchmark

Run from `evals/computer-use` on a dedicated test machine using an installed
cmux build. Keep the normal Computer Use permission policy in place. The runner
only lists windows and reads the explicitly selected fixture; it performs no
actions and saves aggregate results, not tree contents.

Open `fixtures/ax_tree.html?rows=1000` in Chromium or load the same local page
in an Electron test window. Use an exact window title and app_id as reported by
cmux. Set coverage thresholds from the fixture's independently known visible
controls and native provider behavior, before collecting comparative samples.

```sh
python3 -m cueval.tree_bench --title 'CU AX fixture 1000' \
  --app-id '<fixture-app-id>' --revision '<installed-commit>' \
  --min-nodes 100 --min-markers 50 --samples 30 > tree-bench.json
python3 -m unittest cueval.tree_bench_test
```

The title may include a browser-added suffix. For native applications, use a
dedicated fixture window and a unique, stable accessible-name prefix via
`--marker-prefix`. The JSON benchmark verifies unique element IDs, minimum
coverage, expected truncation, and stable marker identities on every repeated
observation. The first observation is distinct from the repeated median and
p95; it does not imply a cold process or OS accessibility provider.

## Native evidence matrix

- Chromium and Electron: same fixture at 100, 1,000 and 4,000 controls. Keep
  viewport, scale, accessibility mode and provider version fixed.
- SwiftUI: dedicated window with named buttons, a nested list, and an editable
  field. Exercise both ordinary and lazy collections; record the actual
  exposed node count independently.
- Native AppKit, UIA and AT-SPI: fixtures with named controls and nested
  containers. Compare both complete and explicitly truncated observations.
  Offscreen controls differ across providers, so predeclare coverage for each
  platform and viewport instead of comparing incompatible node counts.
- Run unchanged observations, then a separate correctness series with
  insertion, removal, reorder, value and focus change, scrolling, window close
  and reopen, and a dropped-notification case. Verify stale element rejection
  and live target identity before permitting cache reuse. The unchanged runner
  is deliberately read-only; mutation and action validation belong in the
  existing fixture test harness.

Use the exact baseline and candidate builds, same worker and same fixture.
Report full sample arrays, p50/p95, first-observation latency, node counts,
provider calls and bytes, worker CPU and peak RSS separately. This runner
currently measures end-to-end MCP JSON observation latency, not OS call time,
CPU or RSS. Collect provider counters and process statistics with native
instrumentation in the subsequent profiling series.

For incremental retrieval, compare snapshots to a fresh full traversal.
An unsupported observer, uncertain generation, overflow, provider disconnect,
or window replacement must invalidate any reusable snapshot. Keep action-time
identity checks and current permission checks intact. A missing notification
alone is insufficient evidence of freshness.
