# Repeated Computer Use concurrency comparisons

After collecting complete owned-fixture benchmark matrices, compare at least three matched baseline/candidate pairs. Keep the installed revisions, machine, fixture content, helper setup, preview setting, rounds and timeout fixed. Alternate baseline-first and candidate-first trial order where practical; record the actual order and preserve every receipt, including failures. This offline tool neither starts a benchmark nor interacts with a desktop.

From evals/computer-use:

```sh
python3 cueval/concurrency_repeat_test.py
python3 -m unittest cueval.concurrency_repeat_test
python3 -m cueval.concurrency_repeat --same-run-conditions \
  --pair base-1.jsonl candidate-1.jsonl \
  --pair base-2.jsonl candidate-2.jsonl \
  --pair base-3.jsonl candidate-3.jsonl
```

The tool reuses the complete-matrix comparator and rejects mixed revisions or workloads and repeated receipt files, including symbolic links and hard links to the same file. It cannot establish independent trials from file names alone. Each concurrency level reports median, minimum, maximum and improved/tied/regressed counts for the paired steady throughput and p95 ratios. Samples are not pooled across runs. A failed observation, setup or cleanup suppresses the aggregate for the affected concurrency level and retains the individual comparison receipts. Zero baseline p95 produces an unavailable ratio summary. These descriptive statistics are not confidence intervals or evidence of causal attribution.

Exit 0 means all supplied cells completed successfully; exit 1 means a valid set contains failed cells; exit 2 means malformed or inconsistent inputs. Compare the separate CPU/RSS receipts alongside the latency and throughput results.
