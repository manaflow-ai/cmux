#!/usr/bin/env python3
"""memory-agents-cron.py says where the app's memory is: per process kind empty and with N chats, each kind's cost
per chat workspace (N - 1: the launch workspace counts in N), and the cmux pages' V8 heap; those rows are shown, never
judged (perf-cron.py REPORT_ONLY_ROW_RE). bench_memory.heap_summary counts each renderer's V8 isolate once (every page of a renderer answers the whole isolate).
Pure functions only: no app, runs on Linux."""

from __future__ import annotations

import ctypes
import importlib.util
import json
import os
import tempfile
import sys
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, "..", file))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


cron = load("memory_agents_cron", "memory-agents-cron.py")
perf_cron = load("perf_cron", "perf-cron.py")
if sys.platform == "darwin":
    import bench_memory as bm  # noqa: E402
else:
    with mock.patch.object(ctypes, "CDLL", mock.MagicMock()):
        import bench_memory as bm  # noqa: E402

MB = 1048576


def sample(label, workspaces, kinds, js_heap=None, failures=0):
    s = {"label": label, "workspaces": workspaces, "pane_failures": failures,
         "total_footprint_mb": round(sum(v for _, v in kinds.values()), 1),
         "kinds": {k: {"count": n, "footprint_mb": v, "rss_mb": v} for k, (n, v) in kinds.items()},
         "processes": [{"kind": k, "pid": 100 + i, "footprint_mb": v} for i, (k, (_, v)) in enumerate(kinds.items())]}
    if js_heap is not None:
        s["js_heap"] = js_heap
    return s


EMPTY = sample("idle-launch", 1, {"app": (1, 400.0), "cef-renderer": (2, 300.0), "cef-gpu": (1, 150.0),
                                  "tui-daemon": (1, 40.0), "acpmux-daemon": (1, 19.1), "cef-utility": (1, 0.4)},
               js_heap={"pages": 2, "used_mb": 30.0, "total_mb": 40.0, "by_path": {}})
TEN = sample("idle-10", 10, {"app": (1, 490.0), "cef-renderer": (4, 750.0), "cef-gpu": (1, 159.0),
                             "tui-daemon": (1, 58.0), "terminal-host": (9, 225.0), "acpmux-daemon": (1, 43.7),
                             "cef-utility": (1, 0.5)},
             js_heap={"pages": 11, "used_mb": 210.0, "total_mb": 265.0, "by_path": {}})


class BreakdownTests(unittest.TestCase):
    def test_per_chat_divides_by_the_chat_workspaces_not_n(self):
        out, rows = cron.breakdown_from({"samples": [EMPTY, TEN]})
        per_chat = out["per_chat"]
        self.assertEqual(per_chat["chats"], 9)
        self.assertEqual(per_chat["total_mb"], round((TEN["total_footprint_mb"] - EMPTY["total_footprint_mb"]) / 9, 1))
        self.assertEqual(per_chat["kinds"]["cef-renderer"], 50.0)
        self.assertEqual(per_chat["kinds"]["terminal-host"], 25.0)
        self.assertEqual(per_chat["kinds"]["app"], 10.0)
        self.assertEqual(per_chat["js_heap_total_mb"], 25.0)
        self.assertEqual(next(iter(per_chat["kinds"])), "cef-renderer", "largest per-chat kind first")
        names = {r["name"]: r["p95"] for r in rows}
        self.assertEqual(names["memory.app_agents.breakdown.per_chat.cef-renderer.footprint_mb"], 50.0)
        self.assertEqual(names["memory.app_agents.breakdown.empty.app.footprint_mb"], 400.0)
        self.assertEqual(names["memory.app_agents.breakdown.10.terminal-host.footprint_mb"], 225.0)
        self.assertEqual(names["memory.app_agents.breakdown.10.js_heap_total_mb"], 265.0)

    def test_small_kinds_fold_into_other(self):
        out, rows = cron.breakdown_from({"samples": [EMPTY, TEN]})
        self.assertNotIn("cef-utility", out["empty"]["kinds"])
        self.assertEqual(out["empty"]["kinds"]["other"], 0.4)
        self.assertFalse(any("cef-utility" in r["name"] for r in rows))

    def test_kinds_sum_to_the_judged_total(self):
        out, _ = cron.breakdown_from({"samples": [EMPTY, TEN]})
        for key in ("empty", "10"):
            self.assertAlmostEqual(sum(out[key]["kinds"].values()), out[key]["total_footprint_mb"], places=1)

    def test_partial_count_gets_no_breakdown_rows(self):
        partial = dict(TEN, workspaces=7)
        out, rows = cron.breakdown_from({"samples": [EMPTY, partial]})
        self.assertNotIn("per_chat", out)
        self.assertFalse(any(".10." in r["name"] for r in rows))
        out, rows = cron.breakdown_from({"samples": [EMPTY, dict(TEN, pane_failures=1)]})
        self.assertNotIn("per_chat", out)

    def test_no_empty_sample_no_breakdown(self):
        self.assertEqual(cron.breakdown_from({"samples": [TEN]}), ({}, []))
        self.assertEqual(cron.breakdown_from({}), ({}, []))

    def test_no_heap_no_heap_rows(self):
        bare = [dict(EMPTY), dict(TEN)]
        for s in bare:
            s.pop("js_heap")
        out, rows = cron.breakdown_from({"samples": bare})
        self.assertNotIn("js_heap_total_mb", out["per_chat"])
        self.assertFalse(any("js_heap" in r["name"] for r in rows))

    def test_dom_per_chat_rows(self):
        with_dom = [dict(EMPTY, js_heap=dict(EMPTY["js_heap"], dom={"pages": 2, "nodes": 3000, "decoded_images": 1, "decoded_mb": 0.5})),
                    dict(TEN, js_heap=dict(TEN["js_heap"], dom={"pages": 11, "nodes": 48000, "decoded_images": 19, "decoded_mb": 9.5}))]
        out, rows = cron.breakdown_from({"samples": with_dom})
        self.assertEqual(out["per_chat"]["dom_nodes"], 5000.0)
        self.assertEqual(out["per_chat"]["dom_decoded_images"], 2.0)
        self.assertEqual(out["per_chat"]["dom_decoded_mb"], 1.0)
        self.assertEqual(out["10"]["js_heap"]["dom"]["nodes"], 48000)
        units = {r["name"]: r["unit"] for r in rows}
        self.assertEqual(units["memory.app_agents.breakdown.per_chat.dom_nodes"], "count")
        self.assertTrue(perf_cron.REPORT_ONLY_ROW_RE.match("memory.app_agents.breakdown.per_chat.dom_nodes"))
        # A sample with a failed page read gets no DOM row: a missing page would read as fewer nodes.
        with_dom[1]["js_heap"]["dom"]["error_count"] = 1
        out, rows = cron.breakdown_from({"samples": with_dom})
        self.assertNotIn("dom_nodes", out["per_chat"])
        self.assertFalse(any("dom_" in r["name"] for r in rows))

    def test_kind_names_are_row_safe(self):
        self.assertEqual(cron.row_key("com.apple.WebKit Helper (GPU)"), "com_apple_webkit_helper_gpu", "a dot would split the row name")
        self.assertEqual(cron.row_key(""), "unknown")

    def test_breakdown_rows_are_report_only_and_the_goal_rows_are_judged(self):
        _, rows = cron.breakdown_from({"samples": [EMPTY, TEN]})
        self.assertTrue(rows)
        for r in rows:
            self.assertTrue(perf_cron.REPORT_ONLY_ROW_RE.match(r["name"]), r["name"])
        for r in cron.rows_from({"samples": [EMPTY, TEN]}):
            self.assertFalse(perf_cron.REPORT_ONLY_ROW_RE.match(r["name"]), r["name"])
        self.assertTrue(perf_cron.REPORT_ONLY_ROW_RE.match("terminal.throughput.ratio"))

    def test_breakdown_rows_belong_to_the_memory_agents_part(self):
        _, rows = cron.breakdown_from({"samples": [EMPTY, TEN]})
        self.assertEqual(perf_cron.part_for_row(rows[0]["name"]), "memory-agents")


SETTLED_EMPTY = sample("settled-launch", 1, {"app": (1, 380.0), "cef-renderer": (2, 250.0), "cef-gpu": (1, 50.0),
                                            "tui-daemon": (1, 40.0)})
SETTLED_TEN = sample("settled-10", 10, {"app": (1, 450.0), "cef-renderer": (3, 430.0), "cef-gpu": (1, 59.0),
                                        "tui-daemon": (1, 58.0), "terminal-host": (9, 225.0)})


def goal_report():
    """What bench_memory.py writes for a whole default run: both phases, and the goal's settled windows."""
    eleven = dict(SETTLED_TEN, label="settled-11", workspaces=11)
    return {"gpu_no_app": {"samples": 30, "device_utilization_pct": 0.4},
            "samples": [EMPTY, windowed(SETTLED_EMPTY, {"app": 0.25}, 0.5), TEN,
                        windowed(SETTLED_TEN, {"tui-daemon": 0.5}, 0.45), windowed(eleven, {"tui-daemon": 0.5}, 0.45)]}


class SettledPhaseTests(unittest.TestCase):
    """The second sample, 150 s after the launch and the last open (bench_memory --settled-at): its own rows under
    memory.app_agents.settled., and the idle rows read what they read before."""

    def test_settled_rows_have_their_own_names(self):
        report = {"samples": [EMPTY, SETTLED_EMPTY, TEN, SETTLED_TEN]}
        rows = {r["name"]: r["p95"] for r in cron.rows_from(report, "settled")}
        self.assertEqual(rows, {
            "memory.app_agents.settled.empty.total_footprint_mb": SETTLED_EMPTY["total_footprint_mb"],
            "memory.app_agents.settled.10.total_footprint_mb": SETTLED_TEN["total_footprint_mb"],
            "memory.app_agents.settled.ratio_vs_empty": round(SETTLED_TEN["total_footprint_mb"] / SETTLED_EMPTY["total_footprint_mb"], 3)})

    def test_idle_rows_ignore_the_settled_samples(self):
        both = {r["name"]: r["p95"] for r in cron.rows_from({"samples": [EMPTY, SETTLED_EMPTY, TEN, SETTLED_TEN]})}
        alone = {r["name"]: r["p95"] for r in cron.rows_from({"samples": [EMPTY, TEN]})}
        self.assertEqual(both, alone, "the rows goals read are unchanged by the second sample")
        self.assertFalse(any(".settled." in name for name in both))
        out, rows = cron.breakdown_from({"samples": [EMPTY, SETTLED_EMPTY, TEN, SETTLED_TEN]})
        self.assertEqual((out, rows), cron.breakdown_from({"samples": [EMPTY, TEN]}))

    def test_settled_breakdown_is_report_only_and_per_chat(self):
        out, rows = cron.breakdown_from({"samples": [EMPTY, SETTLED_EMPTY, TEN, SETTLED_TEN]}, "settled")
        self.assertEqual(out["per_chat"]["chats"], 9)
        self.assertEqual(out["per_chat"]["kinds"]["cef-gpu"], 1.0)
        self.assertEqual(out["per_chat"]["total_mb"], round((SETTLED_TEN["total_footprint_mb"] - SETTLED_EMPTY["total_footprint_mb"]) / 9, 1))
        names = {r["name"] for r in rows}
        self.assertIn("memory.app_agents.breakdown.settled.per_chat.total_mb", names)
        self.assertIn("memory.app_agents.breakdown.settled.10.cef-gpu.footprint_mb", names)
        for r in rows:
            self.assertTrue(perf_cron.REPORT_ONLY_ROW_RE.match(r["name"]), r["name"])
        for r in cron.rows_from({"samples": [SETTLED_EMPTY, SETTLED_TEN]}, "settled"):
            self.assertFalse(perf_cron.REPORT_ONLY_ROW_RE.match(r["name"]), r["name"])
            self.assertEqual(perf_cron.part_for_row(r["name"] + "@cmux20-bench"), "memory-agents")

    def test_no_settled_sample_no_settled_rows(self):
        self.assertEqual(cron.rows_from({"samples": [EMPTY, TEN]}, "settled"), [])
        self.assertEqual(cron.breakdown_from({"samples": [EMPTY, TEN]}, "settled"), ({}, []))

    def test_a_partial_settled_count_gets_no_row(self):
        rows = cron.rows_from({"samples": [SETTLED_EMPTY, dict(SETTLED_TEN, workspaces=8)]}, "settled")
        self.assertEqual([r["name"] for r in rows], ["memory.app_agents.settled.empty.total_footprint_mb"])

    def test_main_passes_settled_at_and_writes_both_phases(self):
        import json
        import tempfile
        with tempfile.TemporaryDirectory() as folder:
            def bench(cmd, cwd, env=None, **_):
                raw = cmd[cmd.index("--out") + 1]
                self.assertEqual(cmd[cmd.index("--settled-at") + 1], "150")
                self.assertEqual(env["CMUX_BENCH_FS_USAGE"], "1")
                with open(raw, "w") as f:
                    json.dump(goal_report(), f)
                return mock.Mock(returncode=0)
            out_json = os.path.join(folder, "report.json")
            with mock.patch.object(cron.subprocess, "run", side_effect=bench), mock.patch("builtins.print"):
                self.assertEqual(cron.main(["--app", "/x.app", "--json", out_json]), 0)
            with open(out_json) as f:
                written = json.load(f)
        names = {r["name"] for r in written["rows"]}
        self.assertIn("memory.app_agents.10.total_footprint_mb", names)
        self.assertIn("memory.app_agents.settled.10.total_footprint_mb", names)
        self.assertIn("memory.app_agents.breakdown.settled.per_chat.total_mb", names)
        self.assertNotIn("incomplete", written)
        self.assertIn("per_chat", written["settled_breakdown"])

    def test_goal_windows_are_missed_only_by_a_run_that_asked_for_them(self):
        import io
        import json
        import tempfile
        for settled_at, code in (("150", 1), ("0", 0)):
            with self.subTest(settled_at=settled_at), tempfile.TemporaryDirectory() as folder:
                def bench(cmd, cwd, **_):
                    with open(cmd[cmd.index("--out") + 1], "w") as f:
                        json.dump({"samples": [EMPTY, TEN]}, f)
                    return mock.Mock(returncode=0)
                out_json = os.path.join(folder, "report.json")
                with mock.patch.object(cron.subprocess, "run", side_effect=bench), mock.patch("builtins.print"), \
                        mock.patch.object(cron.sys, "stderr", io.StringIO()):
                    self.assertEqual(cron.main(["--app", "/x.app", "--json", out_json, "--settled-at", settled_at]), code)
                with open(out_json) as f:
                    missing = json.load(f).get("incomplete", [])
            self.assertEqual(any("settled-11: missing settled sample" in item for item in missing), code == 1, missing)

    def test_raw_bench_output_does_not_collide_with_report(self):
        import json
        import tempfile
        with tempfile.TemporaryDirectory() as folder:
            report_path = os.path.join(folder, "memory-agents.json")

            def bench(cmd, cwd, **_):
                raw = cmd[cmd.index("--out") + 1]
                self.assertEqual(raw, os.path.join(folder, "memory-agents.raw.json"))
                with open(raw, "w") as f:
                    json.dump({"samples": [EMPTY, TEN]}, f)
                return mock.Mock(returncode=0)

            with mock.patch.object(cron.subprocess, "run", side_effect=bench), mock.patch("builtins.print"):
                self.assertEqual(cron.main(["--app", "/x.app", "--json", report_path, "--out", folder,
                                            "--settled-at", "0"]), 0)
            with open(report_path) as f:
                written = json.load(f)
            self.assertIn("memory.app_agents.ratio_vs_empty", {r["name"] for r in written["rows"]})
            self.assertTrue(os.path.exists(os.path.join(folder, "memory-agents.raw.json")))

    def test_missing_raw_bench_output_fails_even_when_bench_returns_zero(self):
        import json
        import tempfile
        with tempfile.TemporaryDirectory() as folder:
            report_path = os.path.join(folder, "report.json")
            raw_path = os.path.join(folder, "memory-agents.json")
            with open(raw_path, "w") as f:
                json.dump({"samples": [EMPTY, TEN]}, f)
            with mock.patch.object(cron.subprocess, "run", return_value=mock.Mock(returncode=0)), mock.patch("builtins.print"):
                self.assertEqual(cron.main(["--app", "/x.app", "--json", report_path, "--out", folder]), 1)
            with open(report_path) as f:
                written = json.load(f)
            self.assertTrue(any("no empty-app sample" in item for item in written["incomplete"]))


class ChatCountTests(unittest.TestCase):
    """memory-per-chat: every run says how many chats opened of how many asked; a short count fails loudly."""

    def test_counts_the_full_sample(self):
        self.assertEqual(cron.chat_counts({"samples": [EMPTY, TEN]}, "10"),
                         [{"expected": 10, "opened": 10, "pane_failures": 0}])

    def test_a_run_that_stopped_early_reports_the_most_it_opened(self):
        partial = dict(TEN, label="idle-7", workspaces=7, pane_failures=2)
        self.assertEqual(cron.chat_counts({"samples": [EMPTY, partial]}, "10"),
                         [{"expected": 10, "opened": 7, "pane_failures": 2}])

    def test_no_sample_reads_zero_opened(self):
        self.assertEqual(cron.chat_counts({}, "10"), [{"expected": 10, "opened": 0, "pane_failures": 0}])

    def test_main_fails_with_the_opened_count(self):
        import io
        import json
        import tempfile
        short = dict(TEN, workspaces=7, pane_failures=3)
        with tempfile.TemporaryDirectory() as folder:
            def bench(cmd, cwd, **_):
                with open(cmd[cmd.index("--out") + 1], "w") as f:
                    json.dump({"samples": [EMPTY, short]}, f)
                return mock.Mock(returncode=0)
            out_json = os.path.join(folder, "report.json")
            err = io.StringIO()
            with mock.patch.object(cron.subprocess, "run", side_effect=bench), mock.patch("builtins.print"), \
                    mock.patch.object(cron.sys, "stderr", err):
                self.assertEqual(cron.main(["--app", "/x.app", "--json", out_json, "--settled-at", "0"]), 1)
            with open(out_json) as f:
                written = json.load(f)
        self.assertEqual(written["chats"], [{"expected": 10, "opened": 7, "pane_failures": 3}])
        self.assertEqual(len(written["incomplete"]), 1)
        self.assertIn("opened 7 of 10", written["incomplete"][0])
        self.assertNotIn("memory.app_agents.ratio_vs_empty", {r["name"] for r in written["rows"]})


class GateTests(unittest.TestCase):
    """memory-per-chat, 2026-11-28: the run's first line says the gates the goal depends on, and a run with one off
    writes no rows unless --allow-gate-off (an A/B)."""

    def run_main(self, report, *extra, launch=None):
        import io
        import json
        import tempfile
        lines, err = [], io.StringIO()
        with tempfile.TemporaryDirectory() as folder:
            calls = []

            def bench(cmd, cwd, **_):
                calls.append(cmd)
                with open(cmd[cmd.index("--out") + 1], "w") as f:
                    json.dump(report, f)
                return mock.Mock(returncode=0)
            out_json = os.path.join(folder, "report.json")
            with mock.patch.object(cron.subprocess, "run", side_effect=bench), \
                    mock.patch.object(cron, "launch_gates", return_value=launch or {"CMUX_NEXT_CHAT_RENDERER_RECYCLE": None}), \
                    mock.patch("builtins.print", side_effect=lambda *a, **k: lines.append(" ".join(map(str, a)))), \
                    mock.patch.object(cron.sys, "stderr", err):
                code = cron.main(["--app", "/x.app", "--json", out_json, "--settled-at", "0", *extra])
            with open(out_json) as f:
                written = json.load(f)
        return code, written, lines, calls

    def test_line_reads_like_the_app(self):
        self.assertEqual(cron.gate_line("launch", {}),
                         "memory-agents: gates (launch) CMUX_NEXT_CHAT_RENDERER_RECYCLE=unset -> on")
        self.assertIn("=1 -> on", cron.gate_line("app", {"CMUX_NEXT_CHAT_RENDERER_RECYCLE": "1"}))
        self.assertIn("=0 -> off", cron.gate_line("app", {"CMUX_NEXT_CHAT_RENDERER_RECYCLE": "0"}))

    def test_gate_on_keeps_rows_and_prints_the_gates_first(self):
        on = {"source": "process", "values": {"CMUX_NEXT_CHAT_RENDERER_RECYCLE": None}}
        code, written, lines, _ = self.run_main({"samples": [EMPTY, TEN], "app_gates": on})
        self.assertEqual(code, 0)
        self.assertTrue(lines[0].startswith("memory-agents: gates (launch)"))
        self.assertIn("memory-agents: gates (app, process) CMUX_NEXT_CHAT_RENDERER_RECYCLE=unset -> on", lines)
        self.assertIn("memory.app_agents.ratio_vs_empty", {r["name"] for r in written["rows"]})

    def test_gate_off_at_launch_runs_nothing(self):
        code, written, _, calls = self.run_main({}, launch={"CMUX_NEXT_CHAT_RENDERER_RECYCLE": "0"})
        self.assertEqual((code, written["rows"], calls), (2, [], []))
        self.assertIn("gate off at launch", written["incomplete"][0])

    def test_gate_off_in_the_app_drops_rows(self):
        off = {"source": "process", "values": {"CMUX_NEXT_CHAT_RENDERER_RECYCLE": "0"}}
        code, written, _, _ = self.run_main({"samples": [EMPTY, TEN], "app_gates": off})
        self.assertNotEqual(code, 0)
        self.assertEqual([r for r in written["rows"] if not r["name"].startswith("memory.app_agents.breakdown")], [])
        self.assertEqual(written["gates"]["app"], off)

    def test_allow_gate_off_keeps_rows_and_passes_env(self):
        off = {"source": "process", "values": {"CMUX_NEXT_CHAT_RENDERER_RECYCLE": "0"}}
        code, written, _, calls = self.run_main({"samples": [EMPTY, TEN], "app_gates": off}, "--allow-gate-off",
                                                "--env", "CMUX_NEXT_CHAT_RENDERER_RECYCLE=0",
                                                launch={"CMUX_NEXT_CHAT_RENDERER_RECYCLE": "0"})
        self.assertEqual(code, 0)
        self.assertIn("memory.app_agents.ratio_vs_empty", {r["name"] for r in written["rows"]})
        self.assertEqual(calls[0][calls[0].index("--env") + 1], "CMUX_NEXT_CHAT_RENDERER_RECYCLE=0")

    def test_bench_memory_reads_the_process_env(self):
        out = "/A.app/Contents/MacOS/cmux --x HOME=/h CMUX_NEXT_CHAT_RENDERER_RECYCLE=0 PATH=/usr/bin"
        self.assertEqual(bm.env_gates(out), {"CMUX_NEXT_CHAT_RENDERER_RECYCLE": "0"})
        self.assertEqual(bm.env_gates("/A.app/Contents/MacOS/cmux HOME=/h"), {"CMUX_NEXT_CHAT_RENDERER_RECYCLE": None})
        self.assertIsNone(bm.env_gates("/A.app/Contents/MacOS/cmux --x"))


class AppVmTests(unittest.TestCase):
    """ram-baseline (CMUX-571): every memory-agents run stores the empty app process's own split."""

    def args(self, *extra):
        import argparse
        ns = argparse.Namespace(app="/A.app", agents="10", settle="20", measure="30", settled_at="150", no_app_vm=False,
                                app_vm_stacks=None)
        for k, v in extra:
            setattr(ns, k, v)
        return ns

    def test_every_run_asks_for_the_app_process_split(self):
        self.assertIn("--app-vm", cron.bench_cmd(self.args(), "/r.json"))

    def test_no_app_vm_leaves_it_out(self):
        self.assertNotIn("--app-vm", cron.bench_cmd(self.args(("no_app_vm", True)), "/r.json"))

    def test_stacks_pass_their_pattern(self):
        cmd = cron.bench_cmd(self.args(("no_app_vm", True), ("app_vm_stacks", "Palette")), "/r.json")
        self.assertIn("--app-vm", cmd)
        self.assertEqual(cmd[cmd.index("--app-vm-stacks") + 1], "Palette")

    def test_the_part_stores_the_empty_samples_split(self):
        import json
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            raw = {"samples": [dict(EMPTY, app_vm={"vmmap": {"rc": 0, "lines": ["MALLOC_SMALL 40M"]}}), TEN]}

            def fake_run(cmd, cwd=None, **_):
                with open(cmd[cmd.index("--out") + 1], "w") as f:
                    json.dump(raw, f)
                return mock.Mock(returncode=0)

            out = os.path.join(d, "report.json")
            with mock.patch.object(cron.subprocess, "run", side_effect=fake_run):
                cron.main(["--app", "/A.app", "--json", out, "--out", d])
            with open(out) as f:
                self.assertEqual(json.load(f)["app_vm"]["vmmap"]["lines"], ["MALLOC_SMALL 40M"])


class HeapSummaryTests(unittest.TestCase):
    def test_counts_each_renderer_isolate_once_and_counts_errors(self):
        # Pages 1 and 2 share renderer 7 (process-per-site): each answers the renderer's whole isolate.
        pages = [{"browser": 1, "origin": "cmux-page://agent", "path": "/chat", "hidden": True, "renderer_clients": [7]},
                 {"browser": 2, "origin": "cmux-page://agent", "path": "/chat", "hidden": False, "renderer_clients": [7]},
                 {"browser": 3, "origin": "cmux-page://home", "path": "/", "renderer_clients": [9]},
                 {"browser": 4, "origin": "cmux-page://agent", "path": "/chat", "renderer_clients": [7]},
                 {"browser": 6, "origin": "cmux-page://agent", "path": "/chat"},
                 {"browser": 5, "origin": "https://example.com", "renderer_clients": [7]}]
        replies = {1: {"usedSize": 190 * MB, "totalSize": 200 * MB}, 2: {"usedSize": 192 * MB, "totalSize": 200 * MB},
                   3: {"usedSize": 5 * MB, "totalSize": 8 * MB}, 4: {"error": "no live page 4"},
                   6: {"usedSize": 3 * MB, "totalSize": 4 * MB}}
        got = bm.heap_summary(pages, replies)
        self.assertEqual(got["pages"], 4)
        self.assertEqual(got["hidden_pages"], 1)
        self.assertEqual(got["renderers"], 3, "renderer 7, renderer 9 and the page with no renderer id")
        self.assertEqual(got["used_mb"], 192.0 + 5.0 + 3.0)
        self.assertEqual(got["total_mb"], 200.0 + 8.0 + 4.0, "the shared isolate counts once, not once per page")
        self.assertEqual(got["by_renderer"][0], {"renderer": 7, "pages": 2, "hidden_pages": 1, "used_mb": 192.0, "total_mb": 200.0})
        self.assertEqual(got["by_path"]["/chat"], {"pages": 3, "hidden_pages": 1})
        self.assertEqual(list(got["by_path"]), ["/chat", "/"])
        self.assertEqual(got["error_count"], 1)
        self.assertEqual(got["errors"], ["no live page 4"])


class PageMapTests(unittest.TestCase):
    def test_names_each_pages_renderer_and_the_renderers_no_page_claims(self):
        pages = [{"browser": 1, "origin": "cmux-page://cmux.agent", "path": "/", "hidden": True, "renderer_clients": [6]},
                 {"browser": 2, "origin": "cmux-page://cmux.agent", "path": "/", "hidden": False, "on_screen": True}]
        got = bm.page_map(pages, {501: 6, 502: 16, 503: 21})
        self.assertEqual(got["pages"][0], {"browser": 1, "path": "/", "origin": "cmux-page://cmux.agent", "hidden": True,
                                           "on_screen": False, "clients": [6]})
        self.assertEqual(got["pages"][1]["clients"], [])
        self.assertEqual(got["unclaimed_renderers"], [{"client": 16, "pid": 502}, {"client": 21, "pid": 503}])

    def test_cef_state_keeps_engine_and_spare_fields_only(self):
        got = bm.cef_state({"state": "ready", "unavailable": None, "spare_window": "ready", "spare_page": "released",
                            "spare_release": "idle 60s", "launch_switches": ["--x"], "footprint_mb": 900})
        self.assertEqual(got, {"state": "ready", "unavailable": None, "spare_window": "ready", "spare_page": "released",
                               "spare_release": "idle 60s"})
        self.assertEqual(bm.cef_state(None), {"error": "no debug.cef reply"})


class DomSummaryTests(unittest.TestCase):
    def test_sums_pages_averages_hidden_and_counts_errors(self):
        pages = [{"browser": 1, "origin": "cmux-page://agent", "path": "/chat", "hidden": True, "renderer_clients": [7]},
                 {"browser": 2, "origin": "cmux-page://agent", "path": "/chat", "hidden": True, "renderer_clients": [7]},
                 {"browser": 3, "origin": "cmux-page://agent", "path": "/chat", "hidden": False, "renderer_clients": [7]},
                 {"browser": 4, "origin": "cmux-page://home", "path": "/", "renderer_clients": [9]},
                 {"browser": 5, "origin": "https://example.com", "renderer_clients": [7]}]
        facts = {1: {"nodes": 4000, "elements": 2500, "images": 3, "decoded_images": 2, "decoded_pixels": 512 * 512},
                 2: {"nodes": 6000, "elements": 3500, "images": 1, "decoded_images": 1, "decoded_pixels": 256 * 512},
                 3: {"nodes": 9000, "images": 0, "decoded_images": 0, "decoded_pixels": 0},
                 4: {"error": "Execution context was destroyed"}, 5: {"nodes": 99999}}
        counters = {7: {"documents": 6, "nodes": 30000, "jsEventListeners": 800}, 9: {"error": "no live page 4"}}
        got = bm.dom_summary(pages, facts, counters)
        self.assertEqual(got["pages"], 3, "a browser tab is not a cmux page; a failed read is not a page")
        self.assertEqual(got["nodes"], 19000)
        self.assertEqual(got["decoded_images"], 3)
        self.assertEqual(got["decoded_mb"], 1.5)
        self.assertEqual(got["hidden_pages"], 2)
        self.assertEqual(got["per_hidden_page"], {"nodes": 5000, "decoded_images": 1.5, "decoded_mb": 0.8})
        self.assertEqual(got["by_path"]["/chat"]["nodes"], 19000)
        self.assertEqual(got["by_renderer"], [{"renderer": 7, "documents": 6, "renderer_nodes": 30000, "live_nodes": 19000,
                                               "listeners": 800}])
        self.assertEqual(got["error_count"], 2)
        self.assertEqual(got["errors"], ["Execution context was destroyed", "no live page 4"])

    def test_reads_the_evaluate_reply(self):
        ok = {"result": {"type": "string", "value": '{"nodes": 12, "decoded_images": 1}'}}
        self.assertEqual(bm.dom_facts_of(ok), {"nodes": 12, "decoded_images": 1})
        self.assertEqual(bm.dom_facts_of({"error": "timed out"}), {"error": "timed out"})
        thrown = {"result": {}, "exceptionDetails": {"exception": {"description": "ReferenceError: x"}}}
        self.assertEqual(bm.dom_facts_of(thrown), {"error": "ReferenceError: x"})
        self.assertIn("error", bm.dom_facts_of({"result": {"value": "not json"}}))


def windowed(s, disk, gpu, seconds=600):
    """A copy of sample s measured over `seconds` (the goal's window), with disk MB/h per kind and its GPU reading."""
    out = dict(s, measure_s=seconds, kinds={k: dict(v, disk_write_mb_per_h=disk.get(k, 0.0)) for k, v in s["kinds"].items()})
    out["disk_write_unmeasured_pids"] = []
    process_keys = {"app", *disk}
    out["processes"] = [
        dict(p, disk_write_bytes=round(disk.get(p["kind"], 0) * 1_000_000 * out["measure_s"] / 3600))
        for p in s["processes"] if p["kind"] in process_keys or p["kind"].startswith("cef-")
    ]
    if gpu is not None:
        out["gpu"] = {"samples": 30, "device_utilization_pct": gpu}
    return out


class IdleGpuDiskTests(unittest.TestCase):
    """Goal idle-gpu-disk: the worst idle window's GPU (minus the Mac with no app) and the app's disk writes."""

    def report(self, base=0.4, empty_gpu=0.6, ten_gpu=1.3, ten_failures=0):
        ten = windowed(dict(TEN, pane_failures=ten_failures), {"acpmux-daemon": 2.5, "tui-daemon": 0.75}, ten_gpu)
        rep = {"samples": [windowed(EMPTY, {"app": 0.5}, empty_gpu), ten]}
        if base is not None:
            rep["gpu_no_app"] = {"samples": 30, "device_utilization_pct": base}
        return rep

    def rows(self, **kw):
        return {r["name"]: r for r in cron.idle_rows(self.report(**kw))}

    def test_worst_window_minus_the_mac_with_no_app(self):
        got = self.rows()
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_gpu_device_pct"]["p95"], 0.9)
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_gpu_device_pct"]["window"], "idle-10")
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_disk_write_mb_per_h"]["p95"], 3.25, "every process of the app's writes, summed")

    def test_gpu_below_the_baseline_reads_zero(self):
        self.assertEqual(self.rows(base=2.0)[cron.BREAKDOWN_PREFIX + "idle_gpu_device_pct"]["p95"], 0.0)

    def test_no_baseline_no_gpu_row(self):
        got = self.rows(base=None)
        self.assertNotIn(cron.BREAKDOWN_PREFIX + "idle_gpu_device_pct", got, "a whole-Mac reading alone counts whatever else the Mac draws")
        self.assertIn(cron.BREAKDOWN_PREFIX + "gpu_device_pct_raw", got)

    def test_a_partial_count_is_no_window(self):
        got = self.rows(ten_failures=1)
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_disk_write_mb_per_h"]["p95"], 0.5)
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_gpu_device_pct"]["p95"], 0.2)

    def test_unmeasured_samples_give_no_rows(self):
        self.assertEqual(cron.idle_rows({"samples": [EMPTY, TEN]}), [])

    def test_partial_metrics_are_report_only(self):
        rows = cron.idle_rows(self.report())
        self.assertTrue(rows)
        for row in rows:
            self.assertTrue(perf_cron.REPORT_ONLY_ROW_RE.match(row["name"]), row["name"])
            self.assertEqual(perf_cron.part_for_row(row["name"]), "memory-agents")

    def settled_report(self, launch_disk=577.5, settled_disk=0.25, settled_gpu=0.5):
        rep = self.report()
        rep["samples"][0] = windowed(EMPTY, {"app": launch_disk}, 0.6)
        rep["samples"] += [windowed(SETTLED_EMPTY, {"app": settled_disk}, settled_gpu),
                           windowed(SETTLED_TEN, {"tui-daemon": 0.5}, 0.45)]
        return rep

    def test_a_run_with_settled_samples_reads_them_not_the_launch(self):
        # cmux17, 2026-11-26 (step 6b4a829c): the idle-launch window, 20 s after a fresh launch, read 577.5 MB/h.
        got = {r["name"]: r for r in cron.idle_rows(self.settled_report())}
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_disk_write_mb_per_h"]["p95"], 0.5)
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_disk_write_mb_per_h"]["window"], "settled-10")
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_gpu_device_pct"]["p95"], 0.1, "settled-launch 0.5 minus the no-app 0.4")
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_gpu_device_pct"]["window"], "settled-launch")

    def test_full_capture_scores_the_settled_empty_and_ten_chats(self):
        report = self.settled_report()
        report["samples"] += [windowed(dict(SETTLED_TEN, label="settled-11", workspaces=11),
                                       {"tui-daemon": 0.5}, 0.45)]
        got = {row["name"]: row for row in cron.idle_rows(report)}
        self.assertEqual((got[cron.GPU_ROW]["p95"], got[cron.GPU_ROW]["window"]), (0.1, "settled-launch"))
        self.assertAlmostEqual(got[cron.DISK_ROW]["p95"], 0.5, places=3)
        self.assertEqual(got[cron.DISK_ROW]["window"], "settled-11")
        self.assertEqual(got[cron.IDLE_COVERAGE_ROW]["p95"], 2)
        self.assertEqual(got[cron.IDLE_WINDOW_ROW]["p95"], cron.GOAL_WINDOW_S, "NOW scores only windows this long")

    def test_partial_capture_names_the_refused_score_gate(self):
        report = self.settled_report()
        report["samples"].append(windowed(dict(SETTLED_TEN, label="settled-11", workspaces=11),
                                           {"app": 0.4}, 0.5))
        report["samples"][-1]["disk_write_unmeasured_pids"] = [999]
        reasons = cron.score_refusal(report, 0.4)
        self.assertIn("settled-11: disk write attribution incomplete", reasons)

    def test_partial_capture_keeps_diagnostics_without_goal_values(self):
        for missing in ("settled-11", "pane", "gpu", "disk", "pid", "engine", "baseline", "empty", "short"):
            with self.subTest(missing=missing):
                report = self.settled_report()
                full = windowed(dict(SETTLED_TEN, label="settled-11", workspaces=11), {"app": 0.4}, 0.5)
                if missing != "settled-11":
                    report["samples"].append(full)
                if missing == "pane":
                    full["pane_failures"] = 1
                if missing == "gpu":
                    del full["gpu"]
                if missing == "disk":
                    del full["processes"][0]["disk_write_bytes"]
                if missing == "pid":
                    full["disk_write_unmeasured_pids"] = [999]
                if missing == "engine":
                    report["samples"][0]["kinds"] = {"app": {}}
                if missing == "baseline":
                    report["gpu_no_app"]["samples"] = 0
                if missing == "short":  # a 30 s window resolves one 64 KiB flush as 7.9 MB/h, 7.9x the target
                    full["measure_s"] = 30
                if missing == "empty":
                    report["samples"][2]["workspaces"] = 2
                names = {row["name"] for row in cron.idle_rows(report)}
                self.assertIn(cron.BREAKDOWN_PREFIX + "gpu_device_pct_raw", names)
                self.assertTrue(names.isdisjoint({cron.GPU_ROW, cron.DISK_ROW, cron.IDLE_COVERAGE_ROW,
                                                  cron.IDLE_WINDOW_ROW}))

    def test_the_launch_writes_stay_as_a_report_only_row(self):
        got = {r["name"]: r for r in cron.idle_rows(self.settled_report())}
        launch = got[cron.BREAKDOWN_PREFIX + "launch_disk_write_mb_per_h"]
        self.assertEqual((launch["p95"], launch["window"]), (577.5, "idle-launch"))
        self.assertTrue(perf_cron.REPORT_ONLY_ROW_RE.match(launch["name"]))

    def test_a_run_without_settled_samples_keeps_the_settle_windows(self):
        got = {r["name"]: r for r in cron.idle_rows(self.report())}
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_disk_write_mb_per_h"]["window"], "idle-10")
        self.assertNotIn(cron.BREAKDOWN_PREFIX + "launch_disk_write_mb_per_h", got)

    def test_a_partial_settled_count_is_no_window(self):
        rep = self.settled_report()
        rep["samples"][-1] = dict(rep["samples"][-1], workspaces=8)
        got = {r["name"]: r for r in cron.idle_rows(rep)}
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "idle_disk_write_mb_per_h"]["window"], "settled-launch")

    def test_the_worst_window_splits_its_writers_report_only(self):
        rep = self.report()
        rep["samples"][1]["kinds"]["acpmux-daemon"]["logical_write_mb_per_h"] = 22.1
        got = {r["name"]: r for r in cron.idle_rows(rep)}
        phys = got[cron.BREAKDOWN_PREFIX + "disk_write_mb_per_h.acpmux-daemon"]
        self.assertEqual((phys["p95"], phys["window"]), (2.5, "idle-10"))
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "disk_write_mb_per_h.tui-daemon"]["p95"], 0.75)
        self.assertEqual(got[cron.BREAKDOWN_PREFIX + "logical_write_mb_per_h.acpmux-daemon"]["p95"], 22.1)
        self.assertNotIn(cron.BREAKDOWN_PREFIX + "logical_write_mb_per_h.tui-daemon", got, "no reading, no row")
        for name in got:
            if ".disk_write_mb_per_h." in name or ".logical_write_mb_per_h." in name:
                self.assertTrue(perf_cron.REPORT_ONLY_ROW_RE.match(name), name)

    def test_the_settled_windows_get_the_goal_window(self):
        import argparse
        ns = argparse.Namespace(app="/A.app", agents="10", settle="20", measure="30", settled_at="150", no_app_vm=False,
                                app_vm_stacks=None, settled_measure=str(cron.GOAL_WINDOW_S))
        cmd = cron.bench_cmd(ns, "/r.json")
        self.assertEqual(cmd[cmd.index("--settled-measure") + 1], "600")
        self.assertEqual(cmd[cmd.index("--measure") + 1], "30", "the --settle windows keep their own")

    def test_the_part_asks_for_gpu_counters(self):
        import argparse
        ns = argparse.Namespace(app="/A.app", agents="10", settle="20", measure="30", settled_at="150", no_app_vm=False,
                                app_vm_stacks=None)
        self.assertIn("--gpu", cron.bench_cmd(ns, "/r.json"))


class EngineTests(unittest.TestCase):
    """memory-per-chat: a run whose app fell back to WebKit (no Chromium) is not the app's ratio (step 372cc971)."""

    WEBKIT_EMPTY = sample("idle-launch", 1, {"app": (1, 176.0), "webkit-webcontent": (3, 518.0)})
    WEBKIT_TEN = sample("idle-10", 10, {"app": (1, 180.0), "webkit-webcontent": (6, 1106.0)})

    def test_chromium_run_is_the_app(self):
        self.assertIsNone(cron.engine_missing({"samples": [EMPTY, TEN]}))

    def test_webkit_only_run_names_the_fallback(self):
        why = cron.engine_missing({"samples": [self.WEBKIT_EMPTY, self.WEBKIT_TEN]})
        self.assertIn("WebKit fallback", why)
        self.assertIn("3 webkit-webcontent", why)

    def test_no_sample_leaves_it_to_the_empty_check(self):
        self.assertIsNone(cron.engine_missing({}))

    def test_webkit_run_names_debug_cef_reason(self):
        empty = dict(self.WEBKIT_EMPTY, cef={"unavailable": {"reason": "notBundled"}})
        why = cron.engine_missing({"samples": [empty, self.WEBKIT_TEN]})
        self.assertIn('debug.cef unavailable: {"reason": "notBundled"}', why)

    def test_main_fails_a_webkit_run(self):
        import json
        import tempfile
        with tempfile.TemporaryDirectory() as folder:
            def bench(cmd, cwd, **_):
                with open(cmd[cmd.index("--out") + 1], "w") as f:
                    json.dump({"samples": [self.WEBKIT_EMPTY, self.WEBKIT_TEN]}, f)
                return mock.Mock(returncode=0)
            out_json = os.path.join(folder, "report.json")
            with mock.patch.object(cron.subprocess, "run", side_effect=bench), mock.patch("builtins.print"), \
                    mock.patch.object(cron.sys, "stderr"):
                self.assertEqual(cron.main(["--app", "/x.app", "--json", out_json, "--settled-at", "0"]), 1)
            with open(out_json) as f:
                written = json.load(f)
        self.assertTrue(any("WebKit fallback" in m for m in written["incomplete"]))


class IdleFilesWrittenTests(unittest.TestCase):
    def test_keeps_the_worst_idle_windows_census(self):
        quiet = {"label": "settled-launch", "measure_s": 600, "workspaces": 1,
                 "kinds": {"app": {"disk_write_mb_per_h": 0.5}}, "files_written": {"top": [{"path": "a"}]}}
        loud = {"label": "settled-10", "measure_s": 600, "workspaces": 10,
                "kinds": {"app": {"disk_write_mb_per_h": 4.0}}, "files_written": {"top": [{"path": "wal"}]}}
        got = cron.idle_files_written({"samples": [quiet, loud]})
        self.assertEqual(got, {"window": "settled-10", "top": [{"path": "wal"}]})

    def test_none_without_a_census(self):
        s = {"label": "idle-launch", "measure_s": 30, "workspaces": 1, "kinds": {"app": {"disk_write_mb_per_h": 1.0}}}
        self.assertIsNone(cron.idle_files_written({"samples": [s]}))
class ReleaseAppTests(unittest.TestCase):
    """The memory rows are the Release (bench) app's: a Debug app (the cached `cmux DEV` of the build part, whose
    bundle carries `<name>.debug.dylib`) read 1035.4 MB where a Release app reads 807-847 MB (ae071ce5 at 824d2970,
    because the controller ran the part without --config=bench). The part refuses a Debug app instead of storing a row."""

    def bundle(self, d, *files):
        macos = os.path.join(d, "cmux DEV split-spring.app", "Contents", "MacOS")
        os.makedirs(macos)
        for name in files:
            open(os.path.join(macos, name), "w").close()
        return os.path.join(d, "cmux DEV split-spring.app")

    def test_a_debug_bundle_is_named(self):
        with tempfile.TemporaryDirectory() as d:
            app = self.bundle(d, "cmux DEV", "cmux DEV.debug.dylib", "__preview.dylib")
            self.assertIn("Debug", cron.app_build_problem(app) or "")

    def test_a_release_bundle_passes(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertIsNone(cron.app_build_problem(self.bundle(d, "cmux DEV")))

    def test_main_stores_no_row_for_a_debug_app(self):
        with tempfile.TemporaryDirectory() as d:
            app = self.bundle(d, "cmux DEV", "cmux DEV.debug.dylib")
            out = os.path.join(d, "report.json")
            with mock.patch.object(cron.subprocess, "run") as run, mock.patch("builtins.print"), \
                    mock.patch.object(cron, "launch_gates", return_value={"CMUX_NEXT_CHAT_RENDERER_RECYCLE": None}):
                status = cron.main(["--app", app, "--json", out])
            run.assert_not_called()
            self.assertEqual(status, 1)
            report = json.load(open(out))
            self.assertEqual(report["rows"], [])
            self.assertIn("Debug", " ".join(report["incomplete"]))


class WriterTraceTests(unittest.TestCase):
    def test_the_bench_traces_each_windows_writers_unless_told_not_to(self):
        self.assertEqual(cron.bench_env({"PATH": "/bin"})["CMUX_BENCH_FS_USAGE"], "1")
        self.assertEqual(cron.bench_env({"PATH": "/bin"})["PATH"], "/bin")
        self.assertEqual(cron.bench_env({"CMUX_BENCH_FS_USAGE": "0"})["CMUX_BENCH_FS_USAGE"], "0")


if __name__ == "__main__":
    unittest.main()
