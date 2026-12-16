# Resource accounting for owned Computer Use benchmarks

On a dedicated macOS or Linux test machine, identify the exact worker/helper PIDs belonging to the installed test build. Supply each PID explicitly; the meter neither discovers other processes nor changes permissions. Run one concurrency level per invocation so the resource receipt matches the workload.

From evals/computer-use, after the concurrent fixture benchmark is available:

```sh
python3 -m unittest cueval.resource_bench_test
python3 -m cueval.resource_bench --owned-fixtures --pid WORKER_PID \
  --out resource-32.json -- \
  python3 -m cueval.concurrent_bench --owned-fixtures \
    --manifest fixtures.json --revision INSTALLED_SHA --sessions 32
```

Add --pid for each additional owned worker to include. The child benchmark's output is unchanged; the resource receipt is a separate JSON file. The initial sample precedes child launch; the last sample follows child exit. The receipt covers setup, the workload, and teardown, not individual calls or just the steady-state phase. Use the same workload and interval for each base/head comparison.

The meter keeps only per-process counters and sampled peaks, rather than retaining the sampling history. On successful runs its accounting memory is bounded by the number of selected processes, independent of the number of samples. The receipt retains the original metrics and simultaneous RSS peak.

The meter reports cumulative CPU seconds over the interval, mean utilization expressed as a percentage of one CPU core (100% = one fully busy core; larger values are possible), per-process sampled peak RSS, and the maximum simultaneous sum of RSS across the explicitly selected processes. The sum may double count shared pages; sampling can miss short peaks. On Linux, the meter reads only the explicitly selected workers' procfs accounting rows: CPU time in kernel clock ticks, start identity in ticks since boot, and RSS in pages. On macOS it retains ps accounting. Use sufficiently long trials on both platforms; compare runs using the same accounting implementation. GPU utilization is null until a supported platform-specific counter is added; Windows is outside this meter's current scope.

Missing processes, changed start-time identity, decreasing CPU counters, sampling failures and timed-out benchmark children invalidate accounting. Linux start identity uses the kernel start tick; macOS start identity remains limited to ps's reported precision. Unreadable or exited Linux workers invalidate accounting instead of falling back to a different source. The deadline applies to the child benchmark and only that child may be terminated on timeout. The meter never signals sampled workers. A failed benchmark exits nonzero even when its resource samples are valid. Preserve the benchmark output and resource receipt with the installed revision and the selected process roles.
