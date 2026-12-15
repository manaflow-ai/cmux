#!/usr/bin/env python3
"""mainline-bench adapters: each parser on a real bench's output (fixtures/mainline_bench/, captured from fleet
runs on 2026-12-15), the median-of-runs aggregation, and the suite config's shape. Pure: no bench, no network.
Run: python3 -I scripts/cmux-next/tests/test_mainline_bench_adapters.py"""

import json
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))

from mainline_bench_adapters import parsers, run, suites  # noqa: E402

FIXTURES = os.path.join(HERE, "fixtures", "mainline_bench")


def fixture(name: str) -> str:
    with open(os.path.join(FIXTURES, name), encoding="utf-8") as fh:
        return fh.read()


class RustParser(unittest.TestCase):
    def test_real_cargo_bench_output(self):
        got = parsers.parse_rust(fixture("rust.txt"))
        # chat-markdown parse, palette rank, api-compat version_pin, cmux-git parse: one metric per case.
        self.assertEqual(got["parse_24_kib_reply"].unit, "us")
        self.assertIn("rank_4_queries_x_2000_commands", got)
        self.assertEqual(got["version_pin_resolve"].unit, "ns")
        self.assertIn("git_parse_file_list_50k", got)
        for sample in got.values():
            self.assertGreater(sample.value, 0)
            self.assertEqual(sample.better, "lower")

    def test_colon_median_line(self):
        got = parsers.parse_rust("version_pin pinned-old: median 13600 ns, p99 19470 ns\n")
        self.assertEqual(got["version_pin_pinned_old"], parsers.Sample(13600.0, "ns"))

    def test_per_unit_line(self):
        got = parsers.parse_rust("stderr_clean ns/line: median 41.5\n")
        self.assertEqual(got["stderr_clean_per_line"], parsers.Sample(41.5, "ns/line"))

    def test_cargo_noise_is_not_a_metric(self):
        noise = "    Finished `bench` profile [optimized] target(s) in 0.31s\n     Running benches/parse.rs\n"
        self.assertEqual(parsers.parse_rust(noise), {})


class PerfRowParser(unittest.TestCase):
    def test_real_webviews_output(self):
        got = parsers.parse_perf_row(fixture("perf-row.txt"))
        self.assertEqual(got["fast_hotpaths.hover_remove.n3000"], parsers.Sample(0.042109, "ms"))
        self.assertIn("session_store_change.subsessions.appended.n3000", got)
        # The human lines around the rows are not rows.
        self.assertNotIn("search_engine.filter_10k", got)

    def test_p95_only_row_and_custom_unit(self):
        got = parsers.parse_perf_row('PERF_ROW {"name":"a.bytes","p95":4096,"unit":"bytes"}\n')
        self.assertEqual(got["a.bytes"], parsers.Sample(4096.0, "bytes"))

    def test_malformed_row_is_skipped(self):
        self.assertEqual(parsers.parse_perf_row("PERF_ROW {not json\n"), {})


class HostPushParser(unittest.TestCase):
    def test_real_bun_test_output(self):
        got = parsers.parse_hostpush(fixture("hostpush.txt"))
        for page in ("appearance", "general", "models", "updates", "devices", "accounts"):
            self.assertEqual(got[f"{page}.push_p50"].unit, "ms")
            self.assertEqual(got[f"{page}.rerendered_per_push"].unit, "count")


class FeedBenchParser(unittest.TestCase):
    def test_real_cargo_test_output(self):
        got = parsers.parse_feedbench(fixture("feedbench.txt"))
        self.assertEqual(len(got), 8)
        self.assertEqual(got["build_log.painted"].unit, "ms/MiB")
        self.assertIn("cjk_log.model", got)


class HotspotParser(unittest.TestCase):
    def test_real_profiler_report(self):
        got = parsers.parse_hotspot(fixture("hotspot.txt"))
        self.assertTrue(any(name.endswith(".layout_ms") for name in got))
        self.assertTrue(all(s.unit in ("ms", "count", "MB") for s in got.values()))

    def test_log_lines_before_the_json(self):
        text = 'booting\n{"scenarios":[{"scenario":"chat-find","metrics":{"layout_ms":22.5,"layouts":3}}]}\n'
        got = parsers.parse_hotspot(text)
        self.assertEqual(got["chat_find.layout_ms"], parsers.Sample(22.5, "ms"))
        self.assertEqual(got["chat_find.layouts"], parsers.Sample(3.0, "count"))


class Aggregate(unittest.TestCase):
    def test_median_of_runs_and_spread(self):
        runs = [{"x": parsers.Sample(v, "ms")} for v in (22, 302, 25, 24, 23)]
        (row,) = run.aggregate(runs, "hotspot")
        self.assertEqual(row["metric"], "hotspot.x")
        self.assertEqual(row["value"], 24)
        self.assertEqual(row["p50"], 24)
        self.assertEqual(row["p95"], 302)
        self.assertEqual(row["n"], 5)
        self.assertEqual((row["unit"], row["better"]), ("ms", "lower"))

    def test_metric_missing_in_a_run_counts_fewer(self):
        runs = [{"x": parsers.Sample(1, "ms")}, {}, {"x": parsers.Sample(3, "ms")}]
        (row,) = run.aggregate(runs)
        self.assertEqual((row["metric"], row["n"], row["value"]), ("x", 2, 2))

    def test_rows_pass_the_row_check(self):
        rows = run.aggregate([parsers.parse_perf_row(fixture("perf-row.txt"))] * 5, "webui")
        self.assertTrue(rows)
        for row in rows:
            self.assertEqual(suites.row_errors(json.dumps(row)), [])


class Config(unittest.TestCase):
    def test_checked_in_config_is_valid(self):
        config = suites.load_config()
        self.assertEqual(suites.config_errors(config), [])
        linux = [s for s in config["suites"] if s["where"] == "linux"]
        self.assertGreaterEqual(len(linux), 5)
        self.assertTrue(any(s["where"] == "mac" for s in config["suites"]))

    def test_config_errors(self):
        bad = {"schema": "x", "suites": [{"name": "a", "cmd": "", "out": "a.json", "timeout_s": 900, "needs": "",
                                          "where": "linux"}]}
        errors = suites.config_errors(bad)
        self.assertIn("schema is not mainline-bench/v1", errors)
        self.assertTrue(any("8-minute" in e for e in errors))
        self.assertTrue(any(".jsonl" in e for e in errors))

    def test_row_errors(self):
        self.assertEqual(suites.row_errors('{"metric":"m","value":1,"p50":1,"p95":2,"n":5,"unit":"ms","better":"lower"}'), [])
        self.assertIn("better must be lower or higher",
                      suites.row_errors('{"metric":"m","value":1,"p50":1,"p95":2,"n":5,"unit":"ms","better":"up"}'))


if __name__ == "__main__":
    unittest.main()
