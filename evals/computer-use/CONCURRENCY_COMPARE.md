# Comparing complete Computer Use concurrency runs

Use one full owned-window matrix from the baseline build and one from the candidate build. See the concurrent_bench harness for fixture preparation. Save each run's JSON lines even if it exits nonzero. Keep the same owned machine, fixtures, helper configuration, preview settings, timeout, and number of rounds; the recorded platform string alone cannot prove those conditions.

From evals/computer-use:

```sh
python3 -m unittest cueval.concurrency_compare_test
python3 -m cueval.concurrency_compare base.jsonl candidate.jsonl --same-run-conditions
```

The comparison requires all six session counts exactly once, a consistent revision per input, matching platform/workload/round count, and one result per session in every round. It recomputes statistics from the raw observations rather than relying on precomputed summaries. First-round and steady-state results are separate. A failed setup, observation, or client cleanup remains visible and suppresses improvement ratios for that cell. Cleanup failures retain any completed observation statistics; subsequent blocked cells remain in the matrix as setup failures. An incomplete or malformed input exits 2; a structurally valid matrix containing failures exits 1; a complete, successful comparison exits 0. The steady throughput ratio is candidate/base (higher is better), while the p95 latency ratio is candidate/base (lower is better). A successful comparison is not proof of a performance improvement: repeat matched runs to estimate variability, and review CPU/RSS receipts separately.
