# Compare concurrency resource cost

Use the complete observation JSONL matrix and the resource meter's separate receipt
for each of its six concurrency cells. Keep installed builds, owned test fixtures,
worker roles, observation rounds, and sampling intervals matched.

Create one resource-index JSONL file per revision, with one entry per session count.
Each entry contains the exact observation revision, session count, distinct names
for the measured process roles, and the unmodified resource meter receipt nested
under `receipt`. For example, a failed resource measurement at one session:

```json
{"revision":"baseline-commit","sessions":1,"roles":["worker","helper"],"receipt":{"accounting_valid":false,"benchmark_exit_code":1,"metrics":null,"sample_errors":["ValueError"]}}
```

For successful entries, embed the complete receipt from resource_bench.py.
Preserve failed entries as well. The index is an explicit operator association;
the offline comparison cannot independently establish that the selected processes
belonged to the recorded observation run or that the machine conditions matched.

From evals/computer-use:

```sh
python3 cueval/concurrency_cost_test.py
python3 -m unittest cueval.concurrency_cost_test
python3 -m cueval.concurrency_cost base.jsonl candidate.jsonl \
  base-resources.jsonl candidate-resources.jsonl --same-run-conditions
```

The comparison retains first and steady observation statistics and reports total
CPU time per completed observation, including setup and teardown, and the maximum
sampled simultaneous sum of RSS. The resource interval must cover the recorded
observation wall times. It checks worker role counts, duplicate PIDs, CPU totals,
RSS peak bounds and sampling interval consistency. Ratios are candidate/base;
lower is better, with a zero baseline reported as unavailable.

Failed benchmark, cleanup or resource cells have no cost ratios. Malformed or
inconsistent matrices are rejected. Exit 0 means valid comparable cells throughout,
1 means a recorded failure, and 2 means invalid inputs. These are whole-cell
resource costs, not per-call instrumentation, physical memory footprint, GPU
measurements or causal attribution.
