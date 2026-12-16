# Concurrent owned-window observations

Run only on a dedicated test machine, with the normal Computer Use policy and permission setup. The workload is read-only: it calls list_windows for a specified fixture app, then get_ui_tree on exact fixture windows. It neither changes policy nor sends input. Use independent owned windows, not tabs sharing one window.

Create a manifest with the fixture app's exact app_id, a unique title and a unique exact accessibility label for each window. For example, for a two-session run:

```json
{
  "app_id": "fixture-app-id",
  "windows": [
    {"title": "CU Scale 01", "marker": "Scale marker 01"},
    {"title": "CU Scale 02", "marker": "Scale marker 02"}
  ]
}
```

From evals/computer-use:

```sh
python3 -m unittest cueval.concurrent_bench_test
python3 -m cueval.concurrent_bench --owned-fixtures --manifest fixtures.json --revision INSTALLED_SHA --sessions 2
```

Supply 32 distinct fixture windows and omit --sessions to run the 1/2/4/8/16/32 matrix. Select the installed test build via the existing cueval arm configuration. Each cell uses independent MCP clients and unique session keys. The first round measures first full-tree calls after setup; subsequent rounds measure repeated calls. It is not a cold worker-start benchmark.

Client initialization and per-session window discovery run in batches of at most eight, outside the observation round timers. A setup failure joins admitted work before cleanup and prevents the next batch from starting.

Each JSON line includes all attempted calls, successful-call percentiles, successful operations per second, failures, and individual observations. Setup failures are separate rows and any failure makes the command exit nonzero. After the observations, cleanup overlaps independent client-close waits with at most eight workers; if thread admission fails, any unclaimed closes run serially. Each client receives one close attempt. If client cleanup fails, the cell retains completed observations and a separate cleanup_error classification. Later requested cells are marked PreviousCleanupError without starting new clients, since earlier clients may remain active. Wrong windows, truncated trees, missing markers and other fixture markers fail validation. No observation bodies or screenshot bytes are retained in the report.

For comparisons, keep the benchmark harness revision, fixture content, machine, OS, permission policy, installed helper version and rounds fixed. Concurrent setup and cleanup are outside reported observation intervals but affect whole-cell resource measurements. Repeat base/head runs. Record CPU, GPU, peak RSS and preview mode separately from owned-runner process accounting; this harness does not measure those counters. Use the scheduler-only lane_scale example to isolate queueing from native observation costs. This workload does not establish action arbitration or takeover correctness; those require their own fixtures.
