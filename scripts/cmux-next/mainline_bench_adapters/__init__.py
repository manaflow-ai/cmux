"""Adapters that turn the output of existing benches into mainline-bench/v1 JSONL rows.

scripts/cmux-next/mainline-bench.json names the suites; each suite's cmd runs `run.py`, which runs
one or more bench commands several times (interleaved rounds), parses each run's output with one of
the parsers in `parsers.py` and writes one row per metric: the median of the runs' values.
"""
