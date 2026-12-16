# SPDX-License-Identifier: MIT
"""Exercise benchmark receipt handling with synthetic, read-only fixture clients."""
import contextlib
import io
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import ModuleType, SimpleNamespace
from unittest.mock import patch

if not __package__:  # Changed test files CI executes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval import concurrent_bench, concurrency_compare


class CleanupReceiptTests(unittest.TestCase):
    def run_benchmark(self, *, fail_setup=None, fail_cleanup=None, sessions=None, close_hook=None):
        windows = [{"title": f"Fixture {i}", "marker": f"Marker {i}"} for i in range(32)]
        manifest = {"app_id": "owned-fixture", "windows": windows}
        created, closed = [], []

        class Client:
            def __init__(self, command, env):
                self.cell = tuple(map(int, env["ACPMUX_COMPUTER_USE_SESSION"].split("-")[-2:]))
                created.append(self.cell)

            def initialize(self):
                if self.cell == fail_setup:
                    raise LookupError("synthetic setup failure")

            def call(self, name, arguments, timeout=5):
                if name == "list_windows":
                    assert arguments == {"app_id": "owned-fixture"}
                    data = {"windows": [{"title": w["title"], "app_id": "owned-fixture",
                                         "window_id": str(i)} for i, w in enumerate(windows)]}
                else:
                    assert name == "get_ui_tree"
                    i = int(arguments["window_id"])
                    assert i == self.cell[1]
                    data = {"window_id": str(i), "truncated": False,
                            "root": {"name": windows[i]["marker"]}}
                return SimpleNamespace(is_error=False, data=data)

            def close(self):
                closed.append(self.cell)
                if close_hook is not None:
                    close_hook(self.cell)
                if self.cell == fail_cleanup:
                    raise RuntimeError("synthetic cleanup failure")

        arms = ModuleType("cueval.arms")
        arms.load_arm = lambda _: {"mcp": {"server_name": "fixture"}}
        arms.mcp_config = lambda *_: {"mcpServers": {"fixture": {
            "command": "synthetic", "args": [], "env": {},
        }}}
        mcp = ModuleType("cueval.mcp")
        mcp.McpClient = Client
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "manifest.json"
            path.write_text(json.dumps(manifest), encoding="utf-8")
            args = ["--owned-fixtures", "--manifest", str(path), "--revision", "fixture-rev",
                    "--rounds", "2", "--timeout", "5"]
            if sessions is not None:
                args += ["--sessions", str(sessions)]
            out = io.StringIO()
            with patch.dict(sys.modules, {"cueval.arms": arms, "cueval.mcp": mcp}):
                with contextlib.redirect_stdout(out):
                    code = concurrent_bench.main(args)
            return code, [json.loads(line) for line in out.getvalue().splitlines()], created, closed

    def test_cleanup_failure_preserves_samples_and_blocks_later_cells(self):
        code, rows, created, closed = self.run_benchmark(fail_cleanup=(2, 1))
        self.assertEqual(code, 1)
        self.assertEqual([r["sessions"] for r in rows], list(concurrent_bench.COUNTS))
        self.assertEqual(created, [(1, 0), (2, 0), (2, 1)])
        self.assertCountEqual(closed, created)
        self.assertEqual(rows[1]["cleanup_error"], "RuntimeError")
        self.assertNotIn("setup_error", rows[1])
        self.assertEqual(rows[1]["summary"]["steady"]["completed"], 2)
        self.assertEqual(len(rows[1]["observations"]), 2)
        for row in rows[2:]:
            self.assertEqual(row["setup_error"], "PreviousCleanupError")
            self.assertNotIn("observations", row)
        result = concurrency_compare.compare(rows, rows)
        self.assertFalse(result["comparable"])
        self.assertTrue(result["cells"][0]["comparable"])
        cell = result["cells"][1]
        self.assertFalse(cell["comparable"])
        self.assertTrue(cell["candidate"]["cleanup_failed"])
        self.assertEqual(cell["candidate"]["steady"]["completed"], 2)
        self.assertNotIn("steady_throughput_ratio", cell)

    def test_setup_and_cleanup_errors_are_both_retained(self):
        code, rows, created, closed = self.run_benchmark(fail_setup=(1, 0), fail_cleanup=(1, 0))
        self.assertEqual(code, 1)
        self.assertEqual(created, [(1, 0)])
        self.assertEqual(closed, created)
        self.assertEqual(rows[0]["setup_error"], "LookupError")
        self.assertEqual(rows[0]["cleanup_error"], "RuntimeError")
        self.assertNotIn("observations", rows[0])
        _, cells = concurrency_compare.matrix(rows)
        self.assertTrue(cells[1]["setup_failed"])
        self.assertTrue(cells[1]["cleanup_failed"])

    def test_successful_cleanup_keeps_successful_cell(self):
        code, rows, created, closed = self.run_benchmark(sessions=2)
        self.assertEqual(code, 0)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["summary"]["steady"]["completed"], 2)
        self.assertNotIn("cleanup_error", rows[0])
        self.assertCountEqual(created, closed)

    def test_cleanup_overlaps_waits_with_a_bounded_worker_count(self):
        gate = threading.Barrier(8, timeout=5)
        lock = threading.Lock()
        active = peak = 0

        def close_hook(_):
            nonlocal active, peak
            with lock:
                active += 1
                peak = max(peak, active)
            try:
                gate.wait()
            finally:
                with lock:
                    active -= 1

        code, rows, created, closed = self.run_benchmark(sessions=32, close_hook=close_hook)
        self.assertEqual(code, 0, rows)
        self.assertCountEqual(closed, created)
        self.assertEqual(peak, 8)
        self.assertEqual(active, 0)

    def test_cleanup_worker_start_failure_still_closes_every_client_once(self):
        executor = concurrent_bench.ThreadPoolExecutor
        for after_enqueue in (False, True):
            attempts = []

            class PartialPool(executor):
                def submit(self, fn, *args, **kwargs):
                    super().submit(fn, *args, **kwargs)
                    raise RuntimeError("synthetic thread start failure after enqueue")

            def make_pool(*args, **kwargs):
                if (kwargs.get("max_workers") == 8
                        and kwargs.get("thread_name_prefix") != "cu-setup"):
                    attempts.append(8)
                    if not after_enqueue:
                        raise RuntimeError("synthetic unavailable cleanup threads")
                    return PartialPool(*args, **kwargs)
                return executor(*args, **kwargs)

            with self.subTest(after_enqueue=after_enqueue):
                with patch.object(concurrent_bench, "ThreadPoolExecutor", side_effect=make_pool):
                    code, rows, created, closed = self.run_benchmark(sessions=32)
                self.assertEqual(attempts, [8])
                self.assertEqual(code, 0, rows)
                self.assertCountEqual(closed, created)
                self.assertEqual(len(closed), len(set(closed)))

    def test_multiple_cleanup_errors_preserve_existing_classification(self):
        def close_hook(cell):
            if cell == (4, 0):
                raise LookupError("first created client")
            if cell == (4, 3):
                raise RuntimeError("last created client")

        code, rows, created, closed = self.run_benchmark(close_hook=close_hook)
        self.assertEqual(code, 1)
        self.assertCountEqual(closed, created)
        self.assertEqual(rows[2]["cleanup_error"], "LookupError")
        self.assertEqual(rows[2]["summary"]["steady"]["completed"], 4)
        self.assertEqual(rows[3]["setup_error"], "PreviousCleanupError")

    def test_invalid_cleanup_error_is_rejected(self):
        code, rows, _, _ = self.run_benchmark()
        self.assertEqual(code, 0)
        for value in (None, "", True, []):
            rows[0]["cleanup_error"] = value
            with self.subTest(value=value), self.assertRaises(ValueError):
                concurrency_compare.matrix(rows)

    def test_setup_overlaps_per_session_resolution_with_bounded_admission(self):
        resolve = concurrent_bench.resolve
        gate = threading.Barrier(8, timeout=5)
        lock = threading.Lock()
        active = peak = 0

        def resolve_hook(*args):
            nonlocal active, peak
            with lock:
                active += 1
                peak = max(peak, active)
            try:
                gate.wait()
                return resolve(*args)
            finally:
                with lock:
                    active -= 1

        with patch.object(concurrent_bench, "resolve", side_effect=resolve_hook):
            code, rows, created, closed = self.run_benchmark(sessions=32)
        self.assertEqual(code, 0, rows)
        self.assertEqual(peak, 8)
        self.assertEqual(active, 0)
        self.assertEqual(len(created), 32)
        self.assertCountEqual(closed, created)
        self.assertEqual(rows[0]["summary"]["steady"]["completed"], 32)

    def test_failed_setup_batch_is_joined_and_stops_later_admission(self):
        resolve = concurrent_bench.resolve
        resolved = []
        resolved_at_close = []

        def resolve_hook(client, prefix, app_id, title):
            resolved.append(title)
            if title == "Fixture 3":
                raise LookupError("earlier fixture failed")
            if title == "Fixture 5":
                raise RuntimeError("later fixture failed")
            return resolve(client, prefix, app_id, title)

        with patch.object(concurrent_bench, "resolve", side_effect=resolve_hook):
            code, rows, created, closed = self.run_benchmark(
                sessions=32, close_hook=lambda _: resolved_at_close.append(len(resolved)))
        self.assertEqual(code, 1)
        self.assertEqual(created, [(32, i) for i in range(8)])
        self.assertCountEqual(resolved, [f"Fixture {i}" for i in range(8)])
        self.assertEqual(resolved_at_close, [8] * 8)
        self.assertCountEqual(closed, created)
        self.assertEqual(rows[0]["setup_error"], "LookupError")
        self.assertNotIn("observations", rows[0])
        self.assertNotIn("cleanup_error", rows[0])

    def test_setup_thread_admission_failure_closes_entire_batch(self):
        executor = concurrent_bench.ThreadPoolExecutor

        class PartialPool(executor):
            def submit(self, fn, *args, **kwargs):
                super().submit(fn, *args, **kwargs)
                raise RuntimeError("synthetic setup thread failure after enqueue")

        for after_enqueue in (False, True):
            def make_pool(*args, **kwargs):
                if kwargs.get("thread_name_prefix") == "cu-setup":
                    if not after_enqueue:
                        raise RuntimeError("synthetic unavailable setup threads")
                    return PartialPool(*args, **kwargs)
                return executor(*args, **kwargs)

            with self.subTest(after_enqueue=after_enqueue):
                with patch.object(concurrent_bench, "ThreadPoolExecutor", side_effect=make_pool):
                    code, rows, created, closed = self.run_benchmark(sessions=32)
                self.assertEqual(code, 1)
                self.assertEqual(created, [(32, i) for i in range(8)])
                self.assertCountEqual(closed, created)
                self.assertEqual(rows[0]["setup_error"], "RuntimeError")
                self.assertNotIn("observations", rows[0])
                self.assertNotIn("cleanup_error", rows[0])


if __name__ == "__main__":
    unittest.main()
