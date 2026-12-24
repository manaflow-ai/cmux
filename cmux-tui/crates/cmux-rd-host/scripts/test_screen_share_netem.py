#!/usr/bin/env python3
"""Pure CLI-shape checks for the screen-sharing netem probe."""
import importlib.util
import io
import json
import multiprocessing
import os
import pathlib
import subprocess
import sys
import tempfile
import types
import threading
import unittest
import unittest.mock


PATH = pathlib.Path(__file__).with_name("screen-share-netem.py")
SPEC = importlib.util.spec_from_file_location("screen_share_netem", PATH)
netem = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(netem)


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class ScreenShareNetemCliTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is ScreenShareNetemCliTests:
            _ensure_fork_pool()

    def _args(self, **kw):
        base = dict(probe=False, drop_seconds=None, blip_at=None, blip_s=2.0, rtt=50.0, loss=0.0,
                    attempts=netem.DEFAULT_ATTEMPTS, timeout=90.0)
        base.update(kw)
        return types.SimpleNamespace(**base)

    def _error(self, msg):
        raise ValueError(msg)

    @_fork_case("ScreenShareNetemCliTests")
    def test_input_latencies_keep_only_viewer_clock_durations(self):
        report = {"g2g_ms": {"n": 2}, "sample_times": [
            {"sent_ns": 10000000000000001, "decoded_ns": 10000000010000001, "capture_us": 0},
            {"sent_ns": 3, "decoded_ns": 3},
        ]}
        self.assertEqual(netem.input_latencies_ms(report), [10.0, 0.0])

    @_fork_case("ScreenShareNetemCliTests")
    def test_input_latencies_require_complete_valid_samples(self):
        for report in ({"g2g_ms": {"n": 1}},
                       {"g2g_ms": {"n": 2}, "sample_times": [{"sent_ns": 1, "decoded_ns": 2}]},
                       {"g2g_ms": {"n": 1}, "sample_times": [{"sent_ns": 2, "decoded_ns": 1}]},
                       {"g2g_ms": {"n": 1}, "sample_times": [{"sent_ns": 1}]},
                       {"g2g_ms": {"n": 1}, "sample_times": [None]}):
            with self.subTest(report=report):
                self.assertIsNone(netem.input_latencies_ms(report))

    @_fork_case("ScreenShareNetemCliTests")
    def test_input_latencies_retain_verified_all_lost_attempt(self):
        report = {"g2g_ms": None, "input_sent": 3, "lost": 3, "sample_times": []}
        self.assertEqual(netem.input_latencies_ms(report), [])
        for change in ({"input_sent": 4}, {"input_sent": 0, "lost": 0},
                       {"lost": True, "input_sent": 1}, {"sample_times": None}):
            with self.subTest(change=change):
                self.assertIsNone(netem.input_latencies_ms(dict(report, **change)))
        self.assertIsNone(netem.input_latencies_ms({"sample_times": []}))

    @_fork_case("ScreenShareNetemCliTests")
    def test_retains_timeout_accounting_without_raw_timestamps(self):
        report = {"g2g_ms": None, "input_sent": 3, "lost": 3, "sample_times": [],
                  "g2g_with_lost_ms": {"n": 3, "lost": 3, "bound_ms": 1000}}
        rec = {}
        netem.retain_input_evidence(rec, report)
        self.assertEqual(rec, {"g2g_ms": None, "input_sent": 3, "lost": 3,
                               "g2g_samples_ms": [], "g2g_with_lost_ms": report["g2g_with_lost_ms"]})
        rec = {}
        netem.retain_input_evidence(rec, {"g2g_ms": None})
        self.assertEqual(rec, {"g2g_ms": None, "lost": None})

    @_fork_case("ScreenShareNetemCliTests")
    def test_first_frame_phases_are_viewer_clock_durations(self):
        start = 10_000_000_000_000_001
        report = {"first_frame_ms": 23.0, "first_frame_times": {
            "start_ns": start, "first_rx_ns": start + 12_000_000,
            "complete_ns": start + 20_000_000, "decoded_ns": start + 23_000_000,
            "capture_us": 1, "presented_ns": 0}}
        rec = {}
        netem.retain_first_frame_evidence(rec, report)
        self.assertEqual(rec, {"first_frame_ms": 23.0, "first_frame_stages_ms": {
            "wait_to_first_receive": 12.0, "first_receive_to_complete": 8.0,
            "complete_to_decode": 3.0}})
        self.assertEqual(sum(rec["first_frame_stages_ms"].values()), rec["first_frame_ms"])

    @_fork_case("ScreenShareNetemCliTests")
    def test_first_frame_phases_keep_partial_and_zero_duration_evidence(self):
        for first_rx in (None, 0, 999, True):
            with self.subTest(first_rx=first_rx):
                rec = {}
                netem.retain_first_frame_evidence(rec, {"first_frame_ms": 1.0,
                    "first_frame_times": {"start_ns": 1000, "first_rx_ns": first_rx,
                        "complete_ns": 1_001_000, "decoded_ns": 1_001_000}})
                self.assertEqual(rec, {"first_frame_ms": 1.0,
                    "first_frame_stages_ms": {"complete_to_decode": 0.0}})

    @_fork_case("ScreenShareNetemCliTests")
    def test_first_frame_phases_reject_unordered_or_missing_windows(self):
        times = {"start_ns": 1000, "first_rx_ns": 1300,
                 "complete_ns": 1200, "decoded_ns": 1400}
        for value in (None, [], times, {**times, "decoded_ns": 900},
                      {**times, "start_ns": True}, {**times, "decoded_ns": None}):
            with self.subTest(value=value):
                rec = {}
                netem.retain_first_frame_evidence(rec, {"first_frame_ms": 0.0004,
                    "first_frame_times": value})
                self.assertEqual(rec, {"first_frame_ms": 0.0004})

    @_fork_case("ScreenShareNetemCliTests")
    def test_benchmark_profile_records_comparable_settings(self):
        args = self._args(workload="marker", size="1920x1080", one_ns=False,
                          blip_at=3.0, timeout=90.0, serve_arg=["private"], host_wrap="private")
        expected = {"workload": "marker", "size": "1920x1080", "sample_budget": 80,
                    "one_ns": False, "trigger_s": 3.0, "timeout_s": 90.0}
        self.assertEqual(netem.benchmark_profile(args, 80, 10.0), expected)
        self.assertIsNone(netem.benchmark_profile(args, 20, None)["trigger_s"])
        self.assertEqual(netem.benchmark_profile(args, 80, netem.SWITCH), expected)

    @_fork_case("ScreenShareNetemCliTests")
    def test_probe_runs_a_baseline_three_drops_and_a_switch_at_50ms_and_1pct(self):
        args = self._args(probe=True, rtt=0.0)
        rows = netem.plan(args, self._error)
        self.assertEqual(rows, [None, 10.0, 60.0, 300.0, netem.SWITCH])
        self.assertEqual((args.rtt, args.loss, args.blip_at, args.attempts), (50, 1, 3, 10))
        self.assertGreaterEqual(args.timeout, 3 + 300 + 30)
        self.assertEqual([netem.row_name(r) for r in rows],
                         ["baseline", "drop-10s", "drop-60s", "drop-300s", "switch"])
        self.assertEqual([netem.row_attempts(args, r) for r in rows], [10, 10, 10, 5, 10])

    @_fork_case("ScreenShareNetemCliTests")
    def test_an_explicit_small_attempt_count_also_bounds_the_long_drop(self):
        args = self._args(probe=True, attempts=3)
        netem.plan(args, self._error)
        self.assertEqual(netem.row_attempts(args, 300.0), 3)
        self.assertEqual(netem.row_attempts(self._args(attempts=7), 300.0), 7)

    @_fork_case("ScreenShareNetemCliTests")
    def test_switch_recovers_only_on_a_marker_sent_after_the_move(self):
        before = {"sent_ns": 100, "decoded_ns": 150}
        after = {"sent_ns": 300, "decoded_ns": 360}
        self.assertTrue(netem.recovered_after_switch(200, [before, after], None))
        self.assertFalse(netem.recovered_after_switch(200, [before], None))
        self.assertFalse(netem.recovered_after_switch(200, [before, after], "viewer silent for 3 s"))
        self.assertFalse(netem.recovered_after_switch(None, [after], None))
        self.assertFalse(netem.recovered_after_switch(200, None, None))

    @_fork_case("ScreenShareNetemCliTests")
    def test_drop_gate_covers_the_switch_row(self):
        records = [{"attempt": 1, "row": "switch", "connect_ms": 5, "recovered_after_drop": False,
                    "host_ended": "viewer silent for 3 s"}]
        self.assertEqual(netem.drop_gate(records, 5_000),
                         ["attempt 1 (switch): did not recover: viewer silent for 3 s"])

    @_fork_case("ScreenShareNetemCliTests")
    def test_probe_keeps_an_explicit_attempt_count(self):
        args = self._args(probe=True, attempts=3)
        netem.plan(args, self._error)
        self.assertEqual(args.attempts, 3)

    @_fork_case("ScreenShareNetemCliTests")
    def test_probe_refuses_its_own_rows_overridden(self):
        with self.assertRaises(ValueError):
            netem.plan(self._args(probe=True, drop_seconds=[5.0]), self._error)

    @_fork_case("ScreenShareNetemCliTests")
    def test_plan_without_probe_is_unchanged(self):
        self.assertEqual(netem.plan(self._args(), self._error), [None])
        self.assertEqual(netem.plan(self._args(blip_at=5.0), self._error), [2.0])
        self.assertEqual(netem.plan(self._args(blip_at=5.0, drop_seconds=[10.0, 60.0]), self._error), [10.0, 60.0])
        with self.assertRaises(ValueError):
            netem.plan(self._args(drop_seconds=[10.0]), self._error)

    @_fork_case("ScreenShareNetemCliTests")
    def test_repeated_drop_durations_are_preserved_as_rows(self):
        args = types.SimpleNamespace(drop_seconds=[10.0, 60.0], blip_at=5.0, blip_s=2.0)
        self.assertEqual(args.drop_seconds, [10.0, 60.0])
        self.assertEqual([f"drop-{duration:g}s" for duration in args.drop_seconds], ["drop-10s", "drop-60s"])

    @_fork_case("ScreenShareNetemCliTests")
    def test_legacy_single_blip_remains_a_single_row(self):
        args = types.SimpleNamespace(drop_seconds=None, blip_at=5.0, blip_s=2.0)
        durations = args.drop_seconds if args.drop_seconds is not None else [args.blip_s]
        self.assertEqual(durations, [2.0])

    @_fork_case("ScreenShareNetemCliTests")
    def test_drop_budget_keeps_bench_alive_for_recovery(self):
        self.assertEqual(netem.sample_budget(20, None), 20)
        self.assertEqual(netem.sample_budget(20, 10, 5), 80)
        self.assertEqual(netem.sample_budget(20, 60, 5), 130)
        self.assertEqual(netem.sample_budget(20, 300, 3), 350)

    @_fork_case("ScreenShareNetemCliTests")
    def test_a_run_with_no_first_frame_fails(self):
        self.assertEqual(netem.run_status([]), 1)
        self.assertEqual(netem.run_status([{"ok": False}, {"ok": False}]), 1)
        self.assertEqual(netem.run_status([{"ok": False}, {"ok": True}]), 0)

    @_fork_case("ScreenShareNetemCliTests")
    def test_a_helper_that_died_at_start_stops_the_run(self):
        dead = types.SimpleNamespace(poll=lambda: 1, returncode=1,
                                     stderr=types.SimpleNamespace(read=lambda: "cannot open display"))
        torn = []
        old = netem.teardown
        netem.teardown = lambda: torn.append(True)
        try:
            with self.assertRaises(SystemExit) as stop:
                netem.started(dead, "Xvfb :99")
        finally:
            netem.teardown = old
        self.assertIn("Xvfb :99 exited 1 at start: cannot open display", str(stop.exception))
        self.assertEqual(torn, [True])
        alive = types.SimpleNamespace(poll=lambda: None)
        self.assertIsNone(netem.started(alive, "testapp"))

    @_fork_case("ScreenShareNetemCliTests")
    def test_a_helper_that_died_at_start_stops_the_ones_before_it(self):
        dead = types.SimpleNamespace(poll=lambda: 1, returncode=1,
                                     stderr=types.SimpleNamespace(read=lambda: "exec failed"))
        killed = []
        xvfb = types.SimpleNamespace(poll=lambda: None, kill=lambda: killed.append("kill"),
                                     wait=lambda: killed.append("wait"))
        old = netem.teardown
        netem.teardown = lambda: None
        try:
            with self.assertRaises(SystemExit):
                netem.started(dead, "testapp", others=[xvfb])
        finally:
            netem.teardown = old
        self.assertEqual(killed, ["kill", "wait"])

    @_fork_case("ScreenShareNetemCliTests")
    def test_readline_deadline_ignores_wall_clock_steps(self):
        for wall in (10_000, -10_000):
            with self.subTest(wall=wall):
                now = [100.0]
                waits = []
                clock = types.SimpleNamespace(
                    monotonic=lambda: now[0],
                    time=unittest.mock.Mock(side_effect=[wall, 10_000]),
                )
                lines = types.SimpleNamespace(take=lambda: None)

                def readable(fds, timeout):
                    self.assertEqual(fds, [lines])
                    waits.append(timeout)
                    now[0] += timeout
                    return []

                with unittest.mock.patch.object(netem, "time", clock), \
                        unittest.mock.patch.object(netem, "_readable", readable):
                    self.assertIsNone(netem.readline(lines, 102.0))
                self.assertEqual(waits, [2.0])
                clock.time.assert_not_called()

    @_fork_case("ScreenShareNetemCliTests")
    def test_readline_returns_buffered_line_without_waiting(self):
        clock = types.SimpleNamespace(
            monotonic=unittest.mock.Mock(side_effect=AssertionError("clock read")),
            time=unittest.mock.Mock(side_effect=AssertionError("wall clock read")),
        )
        lines = types.SimpleNamespace(take=lambda: "ready\n")
        with unittest.mock.patch.object(netem, "time", clock):
            self.assertEqual(netem.readline(lines, 0), "ready\n")

    @_fork_case("ScreenShareNetemCliTests")
    def test_lines_written_in_one_burst_are_all_read(self):
        # The host prints displays, key and candidates in one write; each must come back
        # without another select wake (a buffered readline() hid all but the first).
        import os
        r, w = os.pipe()
        os.write(w, b'{"displays":[]}\n{"key":"ab"}\n{"candidate":"host 10.0.0.1:1"}\n')
        lines = netem.Lines(types.SimpleNamespace(fileno=lambda: r))
        got = [netem.readline(lines, netem.time.monotonic() + 1) for _ in range(3)]
        self.assertEqual([g.strip() for g in got],
                         ['{"displays":[]}', '{"key":"ab"}', '{"candidate":"host 10.0.0.1:1"}'])
        self.assertIsNone(netem.readline(lines, netem.time.monotonic() + 0.05))
        os.write(w, b'{"tail":1}')
        os.close(w)
        self.assertEqual(netem.readline(lines, netem.time.monotonic() + 1), '{"tail":1}')
        self.assertEqual(netem.readline(lines, netem.time.monotonic() + 1), "")
        os.close(r)

    @_fork_case("ScreenShareNetemCliTests")
    def test_recovery_requires_restoration_and_a_live_host(self):
        self.assertFalse(netem.recovered_after_drop(10, False, [50], None))
        self.assertFalse(netem.recovered_after_drop(10, True, [50], "viewer silent for 3 s"))
        self.assertTrue(netem.recovered_after_drop(10, True, [50], None))

    @_fork_case("ScreenShareNetemCliTests")
    def test_recovery_is_the_stall_past_the_drop(self):
        self.assertEqual(netem.recovery_ms(10, [400, 11_250]), 1250.0)
        self.assertEqual(netem.recovery_ms(10, [9_000]), 0.0)
        self.assertIsNone(netem.recovery_ms(None, [50]))
        self.assertIsNone(netem.recovery_ms(10, []))

    @_fork_case("ScreenShareNetemCliTests")
    def test_drop_gate_names_each_attempt_that_failed(self):
        records = [
            {"attempt": 1, "row": "baseline", "ok": True, "connect_ms": 5},
            {"attempt": 2, "row": "drop-10s", "drop_s": 10, "connect_ms": 5,
             "recovered_after_drop": True, "recovery_ms": 900},
            {"attempt": 3, "row": "drop-60s", "drop_s": 60, "connect_ms": 5,
             "recovered_after_drop": False, "host_ended": "viewer silent for 90 s"},
            {"attempt": 4, "row": "drop-60s", "drop_s": 60, "connect_ms": 5,
             "recovered_after_drop": True, "recovery_ms": 7_000},
            {"attempt": 5, "row": "drop-10s", "drop_s": 10, "error": "refused"},
        ]
        self.assertEqual(netem.drop_gate(records, 5_000), [
            "attempt 3 (drop-60s): did not recover: viewer silent for 90 s",
            "attempt 4 (drop-60s): recovered in 7000 ms, over 5000 ms",
            "attempt 5 (drop-10s): never connected: refused",
        ])
        self.assertEqual(netem.drop_gate(records[:2], 5_000), [])

    def _gate_record(self, **kw):
        return dict(dict(attempt=1, row="drop-10s", drop_s=10, connect_ms=5,
                         recovered_after_drop=True, recovery_ms=900), **kw)

    @_fork_case("ScreenShareNetemCliTests")
    def test_gate_missing_or_invalid_recovery_timing(self):
        for value in (None, float("nan"), float("inf"), -1, True, "900"):
            with self.subTest(value=value):
                self.assertEqual(netem.drop_gate([self._gate_record(recovery_ms=value)], 1000),
                                 ["attempt 1 (drop-10s): missing or invalid recovery timing"])
        rec = self._gate_record()
        del rec["recovery_ms"]
        self.assertEqual(netem.drop_gate([rec], 1000),
                         ["attempt 1 (drop-10s): missing or invalid recovery timing"])

    @_fork_case("ScreenShareNetemCliTests")
    def test_gate_invalid_connection_timing(self):
        for value in (None, float("nan"), float("inf"), -1, True, "5"):
            with self.subTest(value=value):
                self.assertEqual(netem.drop_gate([self._gate_record(connect_ms=value)], 1000),
                                 ["attempt 1 (drop-10s): missing or invalid connection timing"])

    @_fork_case("ScreenShareNetemCliTests")
    def test_gate_invalid_bound(self):
        for bound in (None, float("nan"), float("inf"), -1, True, "1000"):
            with self.subTest(bound=bound):
                with self.assertRaises(ValueError):
                    netem.drop_gate([self._gate_record()], bound)

    @_fork_case("ScreenShareNetemCliTests")
    def test_gate_zero_and_equal_bound(self):
        self.assertEqual(netem.drop_gate([self._gate_record(connect_ms=0, recovery_ms=0),
                                         self._gate_record(recovery_ms=1000)], 1000), [])
        self.assertEqual(netem.drop_gate([self._gate_record(recovery_ms=1001)], 1000),
                         ["attempt 1 (drop-10s): recovered in 1001 ms, over 1000 ms"])

    @_fork_case("ScreenShareNetemCliTests")
    def test_gate_preserves_failure_order_and_ignores_baseline(self):
        records = [self._gate_record(row="baseline", drop_s=None, connect_ms=None),
                   self._gate_record(recovered_after_drop=False, recovery_ms=None, host_ended="closed"),
                   self._gate_record(attempt=2, row="switch", drop_s=None, recovery_ms=None)]
        self.assertEqual(netem.drop_gate(records, 1000),
                         ["attempt 1 (drop-10s): did not recover: closed",
                          "attempt 2 (switch): missing or invalid recovery timing"])

    @_fork_case("ScreenShareNetemCliTests")
    def test_gate_cli_rejects_invalid_bound_before_setup(self):
        for bound in ("nan", "inf", "-1"):
            with self.subTest(bound=bound):
                with unittest.mock.patch("sys.argv", ["netem", "rd", "--blip-at", "3",
                                                      "--gate-recovery-ms", bound]), \
                        unittest.mock.patch.object(netem, "setup") as setup, \
                        unittest.mock.patch("sys.stderr", new_callable=io.StringIO) as err:
                    with self.assertRaises(SystemExit) as exit_:
                        netem.main()
                self.assertEqual(exit_.exception.code, 2)
                self.assertIn("must be finite and nonnegative", err.getvalue())
                setup.assert_not_called()

    @_fork_case("ScreenShareNetemCliTests")
    def test_stage_join_indexes_input_history_once(self):
        class CountedRecord(dict):
            reads = 0

            def __getitem__(self, key):
                if key == "recv_us":
                    CountedRecord.reads += 1
                return super().__getitem__(key)

        log = [CountedRecord(recv_us=i, inject_us=i + 250) for i in range(1, 2049)]
        samples = [{"sent_ns": i * 1000, "decoded_ns": i * 1000 + 1_000_000}
                   for i in range(2048, 1920, -1)]
        rows = netem.stage_samples(samples, log)
        self.assertEqual(rows, [{"total": 1.0, "up": 0.0, "inject": 0.25}] * len(samples))
        self.assertLessEqual(CountedRecord.reads, 3 * len(log) + 3 * len(samples))

    @_fork_case("ScreenShareNetemCliTests")
    def test_stage_join_preserves_first_match_and_sample_order(self):
        log = [{"recv_us": 2000, "inject_us": 2300},
               {"recv_us": 1000, "inject_us": 1100},
               {"recv_us": 1000, "inject_us": 1200}]
        samples = [{"sent_ns": i, "decoded_ns": i + 1_000_000}
                   for i in (1_500_000, 1_000_000, 2_001_000, 999_000)]
        self.assertEqual(netem.stage_samples(samples, log), [
            {"total": 1.0, "up": 0.5, "inject": 0.3},
            {"total": 1.0, "up": 0.0, "inject": 0.1},
            {"total": 1.0},
            {"total": 1.0, "up": 0.001, "inject": 0.1},
        ])

    @_fork_case("ScreenShareNetemCliTests")
    def test_stage_join_splits_a_key_press_on_one_clock(self):
        # Viewer ns and host µs on one CLOCK_MONOTONIC: key sent at 1000 µs.
        sample = {"sent_ns": 1_000_000, "capture_us": 3_000, "complete_ns": 9_000_000,
                  "decoded_ns": 10_000_000}
        log = [
            {"inject_us": 1_200, "recv_us": 1_100},
            {"inject_us": 1_210, "recv_us": 1_100},  # the key's release, same datagram
            {"release_us": 3_000, "damage_us": 2_500, "encoded_us": 7_000, "sent_us": 7_500,
             "encoded_bytes": 70, "idr": False},
        ]
        [row] = netem.stage_samples([sample], log)
        self.assertEqual(row["up"], 0.1)
        self.assertEqual(row["inject"], 0.1)
        self.assertEqual(row["draw_damage"], 1.3)
        self.assertEqual(row["gate"], 0.5)
        self.assertEqual(row["encode"], 4.0)
        self.assertEqual(row["send"], 0.5)
        self.assertEqual(row["down"], 1.5)
        self.assertEqual(row["decode"], 1.0)
        self.assertEqual(row["total"], 9.0)
        self.assertIn("| encode | 1 | 4.00 | 4.00 |", netem.stage_table([row]))

    @_fork_case("ScreenShareNetemCliTests")
    def test_capture_start_splits_the_readback_out_of_the_gate(self):
        sample = {"sent_ns": 1_000_000, "capture_us": 3_000, "decoded_ns": 10_000_000}
        log = [{"release_us": 3_000, "capture_start_us": 2_700, "damage_us": 2_500,
                "encoded_us": 7_000}]
        [row] = netem.stage_samples([sample], log)
        self.assertEqual(row["gate"], 0.2)
        self.assertEqual(row["capture"], 0.3)
        self.assertEqual(row["encode"], 4.0)
        self.assertIn("| capture | 1 | 0.30 | 0.30 |", netem.stage_table([row]))

    @_fork_case("ScreenShareNetemCliTests")
    def test_stages_read_the_capture_end_once_release_is_the_gate(self):
        # Since the stage ledger, `release_us` is the gate's release and `capture_us` the capture
        # end: the join and the capture stage use `capture_us`, the encode `encode_start_us`.
        sample = {"sent_ns": 1_000_000, "capture_us": 3_000, "decoded_ns": 10_000_000}
        log = [{"release_us": 2_600, "capture_start_us": 2_700, "capture_us": 3_000,
                "encode_start_us": 3_100, "damage_us": 2_500, "encoded_us": 7_100}]
        [row] = netem.stage_samples([sample], log)
        self.assertEqual(row["gate"], 0.2)
        self.assertEqual(row["capture"], 0.3)
        self.assertEqual(row["encode"], 4.0)

    @_fork_case("ScreenShareNetemCliTests")
    def test_stage_join_leaves_unknown_ends_out(self):
        sample = {"sent_ns": 1_000_000, "capture_us": 5_000, "decoded_ns": 10_000_000}
        [row] = netem.stage_samples([sample], [])
        self.assertEqual(row, {"total": 9.0})


class ScreenShareNetemSetupTests(unittest.TestCase):
    """A runner that cannot shape the link (an fsr-* 6.1 kernel with no sch_netem, run 46199228282) is a setup
    failure with tc's own words, exit 3, never a traceback the gate reports as a drop that did not recover."""

    @classmethod
    def setUpClass(cls):
        if cls is ScreenShareNetemSetupTests:
            _ensure_fork_pool()


    @_fork_case("ScreenShareNetemSetupTests")
    def test_a_failed_tc_qdisc_exits_setup_failed_naming_the_command_and_its_error(self):
        ran = []

        def fake_sh(cmd, check=True):
            ran.append(cmd)
            failed = " tc qdisc " in cmd
            return types.SimpleNamespace(returncode=2 if failed else 0, stdout="",
                                         stderr="Error: Specified qdisc kind is unknown." if failed else "")

        args = types.SimpleNamespace(rtt=50.0, loss=0.0)
        real = netem.sh
        netem.sh = fake_sh
        try:
            with self.assertRaises(SystemExit) as exit_, \
                    unittest.mock.patch("sys.stderr", new_callable=io.StringIO) as err:
                netem.setup(args)
        finally:
            netem.sh = real
        self.assertEqual(exit_.exception.code, netem.SETUP_FAILED)
        self.assertIn("Specified qdisc kind is unknown", err.getvalue())
        self.assertIn("tc qdisc replace dev vh root netem delay 25.0ms", err.getvalue())
        self.assertIn("modprobe sch_netem", ran)
        self.assertTrue(ran[-1].startswith("ip netns del"), "a failed setup tears the namespaces down")

    @_fork_case("ScreenShareNetemSetupTests")
    def test_the_drop_gate_asks_for_a_runner_with_netem(self):
        root = PATH.parents[4]
        workflow = (root / ".github/workflows/screen-share-drop-gate.yml").read_text(encoding="utf-8")
        runs_on = next(line for line in workflow.splitlines() if line.strip().startswith("runs-on:"))
        route = runs_on.split(" #", 1)[0].strip()
        self.assertTrue(route.endswith("|| 'cmux-has-netem' }}"), route)
        self.assertIn("github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04'", route)
        self.assertIn('"$status" -eq 3', workflow, "the step names a setup failure, not a failed drop")

    @_fork_case("ScreenShareNetemSetupTests")
    def test_the_drop_gate_needs_no_password_for_root(self):
        # AsRoot: the cmux-has-netem VM's sudo asks for a password for anything but tc (run 47981345666).
        root = PATH.parents[4]
        workflow = (root / ".github/workflows/screen-share-drop-gate.yml").read_text(encoding="utf-8")
        for line in workflow.splitlines():
            if line.strip().startswith("sudo") or " sudo " in line.split("#", 1)[0]:
                self.fail(f"a sudo the cmux-has-netem VM would ask a password for: {line.strip()}")
        self.assertIn("scripts/as-root.sh --net python3 cmux-tui/crates/cmux-rd-host/scripts/screen-share-netem.py", workflow)
        self.assertIn('"$as_root" env -u BASH_ENV bash scripts/ci/apt-retry.sh ', workflow)

    @_fork_case("ScreenShareNetemSetupTests")
    def test_as_root_runs_the_command_with_its_status(self):
        import subprocess, tempfile
        script = PATH.parent / "as-root.sh"
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = pathlib.Path(tmp)
            # No root, no passwordless sudo: the Docker route, with a docker that runs the chroot's command here.
            (bin_dir / "id").write_text("#!/bin/sh\necho 1001\n")
            (bin_dir / "sudo").write_text("#!/bin/sh\nexit 1\n")
            (bin_dir / "docker").write_text(
                "#!/bin/bash\n"
                "[ \"$1\" = info ] && exit 0\n"
                "while [ \"$1\" != chroot ]; do shift; done\n"
                "shift 2\n"
                "exec \"$@\"\n"
            )
            for name in ("id", "sudo", "docker"):
                (bin_dir / name).chmod(0o755)
            env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "KEEP": "two\nlines", "BASH_FUNC_x%%": "() { :; }"}
            run = subprocess.run(
                [str(script), "bash", "-c", 'printf "%s|%s|%s" "$KEEP" "$1" "$PWD"; exit 7', "-", "a b"],
                cwd=tmp, env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(run.returncode, 7, run.stderr)
            self.assertEqual(run.stdout, f"two\nlines|a b|{os.path.realpath(tmp)}")



class ScreenShareNetemSummaryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is ScreenShareNetemSummaryTests:
            _ensure_fork_pool()

    def summary_table(self, records):
        script = PATH.with_name("screen-share-netem-summary.py")
        with tempfile.TemporaryDirectory() as tmp:
            log = pathlib.Path(tmp) / "attempts.jsonl"
            log.write_text("".join(json.dumps(record) + "\n" for record in records), encoding="utf-8")
            output = subprocess.check_output([sys.executable, str(script), str(log)], text=True)
        return [[cell.strip() for cell in line.strip("|").split("|")]
                for line in output.splitlines()]

    def summary_rows(self, records):
        return self.summary_table(records)[2:]

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_markdown_header_matches_rows(self):
        for records in ([], [{"row": "baseline", "connect_ms": 10}, {"row": "switch", "ok": False}]):
            with self.subTest(records=records):
                table = self.summary_table(records)
                self.assertEqual(len(table[0]), 13)
                self.assertEqual(table[1], ["---"] * len(table[0]))
                self.assertTrue(all(len(row) == len(table[0]) for row in table[2:]))

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_first_frame_reports_sample_coverage(self):
        rows = self.summary_rows([
            {"row": "baseline", "connect_ms": 10, "first_frame_ms": 0},
            {"row": "baseline", "connect_ms": 20, "first_frame_ms": None},
            {"row": "baseline", "ok": False},
            {"row": "switch", "ok": False},
        ])
        self.assertEqual([row[6] for row in rows], ["0/0 (1/3)", "-/- (0/1)"])

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_first_frame_reports_full_coverage(self):
        rows = self.summary_rows([{"first_frame_ms": 12}, {"first_frame_ms": 12}])
        self.assertEqual(rows[0][6], "12/12 (2/2)")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_first_frame_phase_coverage(self):
        rows = self.summary_rows([
            {"first_frame_ms": 23, "first_frame_stages_ms": {
                "wait_to_first_receive": 12, "first_receive_to_complete": 8, "complete_to_decode": 3}},
            {"first_frame_ms": 12, "first_frame_stages_ms": {"complete_to_decode": 0}},
            {"ok": False},
        ])
        self.assertEqual(rows[0][6],
            "12/23 (2/3); wait 12/12 (1/3); receive 8/8 (1/3); decode 0/3 (2/3)")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_first_frame_invalid_phase_evidence(self):
        rows = self.summary_rows([
            {"first_frame_ms": 20, "first_frame_stages_ms": {
                "wait_to_first_receive": True, "first_receive_to_complete": float("nan"), "complete_to_decode": -1}},
            {"first_frame_ms": None, "first_frame_stages_ms": []},
        ])
        self.assertEqual(rows[0][6],
            "20/20 (1/2); wait -/- (0/2); receive -/- (0/2); decode -/- (0/2)")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_first_frame_phases_respect_profiles(self):
        rows = self.summary_rows([
            {"benchmark_profile": {"workload": "marker"}, "first_frame_ms": 10,
             "first_frame_stages_ms": {"complete_to_decode": 0}},
            {"benchmark_profile": {"workload": "motion"}, "first_frame_ms": 30,
             "first_frame_stages_ms": {"complete_to_decode": 20}},
        ])
        self.assertEqual(len(rows), 2)
        self.assertIn("decode 0/0 (1/1)", rows[0][6])
        self.assertIn("decode 20/20 (1/1)", rows[1][6])

    @staticmethod
    def timeout_record(samples, lost, bound=1000):
        n = len(samples) + lost
        return dict(g2g_ms=dict(n=len(samples), p50=20, p95=20) if samples else None,
                    g2g_samples_ms=samples, lost=lost, input_sent=n,
                    g2g_with_lost_ms=dict(n=n, lost=lost, bound_ms=bound))

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_timeout_inclusive_tail(self):
        row = self.summary_rows([self.timeout_record([20] * 90, 10)])[0]
        self.assertEqual(row[4], "90/100")
        self.assertEqual(row[7], "20/20")
        self.assertEqual(row[10], "20/1000/1000 (1/1 complete; bound 1000)")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_timeout_all_lost(self):
        row = self.summary_rows([self.timeout_record([], 3)])[0]
        self.assertEqual(row[4], "0/3")
        self.assertEqual(row[10], "1000/1000/1000 (1/1 complete; bound 1000)")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_timeout_incomplete_evidence(self):
        for other in ({"ok": False},
                      {"g2g_ms": {"n": 1, "p50": 10, "p95": 10}, "lost": 0},
                      dict(self.timeout_record([20], 1), input_sent=3),
                      dict(self.timeout_record([20], 1), g2g_samples_ms=[float("nan")])):
            with self.subTest(other=other):
                row = self.summary_rows([self.timeout_record([20], 0), other])[0]
                self.assertEqual(row[10], "-/-/- (1/2 complete)")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_timeout_mixed_bounds(self):
        row = self.summary_rows([self.timeout_record([20], 1),
                                 self.timeout_record([20], 1, 2000)])[0]
        self.assertEqual(row[10], "-/-/- (2/2 complete; mixed bounds)")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_timeout_rank_after_bound_and_ties(self):
        row = self.summary_rows([self.timeout_record([5, 1500], 1)])[0]
        self.assertEqual(row[10], "1000/1500/1500 (1/1 complete; bound 1000)")
        row = self.summary_rows([self.timeout_record([20], 1)])[0]
        self.assertEqual(row[10], "1000/1000/1000 (1/1 complete; bound 1000)")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_separates_benchmark_profiles(self):
        base = {"row": "baseline", "rtt_ms": 50, "loss_pct": 1,
                "benchmark_profile": {"workload": "marker", "size": "1920x1080",
                                      "sample_budget": 20, "one_ns": False,
                                      "trigger_s": None, "timeout_s": 90}}
        for field, value in (("workload", "motion"), ("size", "3840x2160"),
                             ("sample_budget", 100), ("one_ns", True),
                             ("trigger_s", 3), ("timeout_s", 120)):
            with self.subTest(field=field):
                changed = dict(base, benchmark_profile=dict(base["benchmark_profile"], **{field: value}))
                rows = self.summary_rows([dict(base, ok=True, connect_ms=20), dict(changed, ok=False)])
                self.assertEqual(len(rows), 2)
                self.assertEqual(sorted(r[2] for r in rows), ["0/1", "1/1"])
                self.assertTrue(all("profile " in r[1] for r in rows))

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_merges_equivalent_profiles_and_keeps_legacy_separate(self):
        profile = {"size": "1920x1080", "workload": "marker"}
        reverse = dict(reversed(list(profile.items())))
        rows = self.summary_rows([
            {"row": "baseline", "benchmark_profile": profile, "ok": True, "connect_ms": 20},
            {"row": "baseline", "benchmark_profile": reverse, "ok": True, "connect_ms": 30},
            {"row": "baseline", "ok": False},
        ])
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0][1:3], ["baseline", "0/1"])
        self.assertIn("profile ", rows[1][1])
        self.assertEqual(rows[1][2], "2/2")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_profile_does_not_break_table_columns(self):
        rows = self.summary_rows([{"row": "baseline", "benchmark_profile": {"workload": "a|b"}}])
        self.assertEqual(len(rows[0]), 13)
        self.assertIn("a&#124;b", rows[0][1])

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_keeps_failed_rows_without_bandwidth(self):
        rows = self.summary_rows([
            {"attempt": 1, "row": "drop-10s", "ok": False, "error": "refused"},
            {"attempt": 2, "row": "drop-10s", "ok": False, "connect_ms": 50},
        ])
        self.assertEqual(len(rows), 1)
        self.assertEqual(len(rows[0]), 13)
        self.assertEqual(rows[0][1:4], ["drop-10s", "1/2", "0/2"])
        self.assertEqual(rows[0][-1], "-")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_keeps_successful_rows_with_missing_or_zero_bandwidth(self):
        rows = self.summary_rows([
            {"attempt": 1, "row": "baseline", "ok": True, "connect_ms": 20},
            {"attempt": 2, "row": "switch", "ok": True, "connect_ms": 30, "mbit_per_s": 0},
        ])
        self.assertEqual(len(rows), 2)
        self.assertEqual([row[1:4] for row in rows], [
            ["baseline", "1/1", "1/1"], ["switch", "1/1", "1/1"],
        ])
        self.assertEqual([row[-1] for row in rows], ["-", "0.00"])

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_ignores_timing_footer(self):
        rows = self.summary_rows([
            {"attempt": 1, "row": "baseline", "ok": True, "connect_ms": 20, "mbit_per_s": 1.25},
            {"stages": [{"total": 20}]},
        ])
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0][1:4], ["baseline", "1/1", "1/1"])
        self.assertEqual(rows[0][-1], "1.25")


    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_separates_rtt_and_loss(self):
        rows = self.summary_rows([
            {"row": "baseline", "rtt_ms": 2, "loss_pct": 0, "ok": True, "connect_ms": 10},
            {"row": "baseline", "rtt_ms": 2, "loss_pct": 0, "ok": True, "connect_ms": 20},
            {"row": "baseline", "rtt_ms": 80, "loss_pct": 0, "ok": True, "connect_ms": 90},
            {"row": "baseline", "rtt_ms": 80, "loss_pct": 5, "ok": False},
        ])
        self.assertEqual([row[1:4] for row in rows], [
            ["baseline (RTT 2 ms, loss 0%)", "2/2", "2/2"],
            ["baseline (RTT 80 ms, loss 0%)", "1/1", "1/1"],
            ["baseline (RTT 80 ms, loss 5%)", "0/1", "0/1"],
        ])
        self.assertEqual([row[5] for row in rows], ["10/20", "90/90", "-/-"])

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_does_not_treat_unknown_conditions_as_zero(self):
        rows = self.summary_rows([
            {"row": "baseline", "rtt_ms": 0, "loss_pct": 0, "ok": True, "connect_ms": 10},
            {"row": "baseline", "rtt_ms": 0, "ok": False},
            {"row": "baseline", "loss_pct": 0, "ok": False},
            {"row": "baseline", "ok": False},
        ])
        self.assertEqual([row[1:4] for row in rows], [
            ["baseline (RTT 0 ms, loss 0%)", "1/1", "1/1"],
            ["baseline (RTT 0 ms, loss unknown)", "0/1", "0/1"],
            ["baseline (RTT unknown, loss 0%)", "0/1", "0/1"],
            ["baseline", "0/1", "0/1"],
        ])


    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_pools_individual_shown_samples(self):
        rows = self.summary_rows([
            {"row": "baseline", "g2g_ms": {"n": 99, "p50": 10, "p95": 10},
             "g2g_samples_ms": [10] * 99, "lost": 2},
            {"row": "baseline", "g2g_ms": {"n": 1, "p50": 1000, "p95": 1000},
             "g2g_samples_ms": [1000]},
            {"row": "baseline", "ok": False},
        ])
        self.assertEqual(rows[0][4], "100/102")
        self.assertEqual(rows[0][7], "10/10")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_marks_legacy_or_incomplete_samples(self):
        complete = {"row": "baseline", "g2g_ms": {"n": 2, "p50": 10, "p95": 20},
                    "g2g_samples_ms": [10, 20]}
        legacy = {"row": "baseline", "g2g_ms": {"n": 3, "p50": 50, "p95": 60}}
        for extra in ({}, {"g2g_samples_ms": [50]}, {"g2g_samples_ms": [50, -1, 60]}):
            with self.subTest(extra=extra):
                rows = self.summary_rows([complete, {**legacy, **extra}])
                self.assertEqual(rows[0][7], "30/60 (attempt aggregates)")

    @_fork_case("ScreenShareNetemSummaryTests")
    def test_summary_pooled_percentiles_match_viewer_rounding(self):
        rows = self.summary_rows([
            {"row": "baseline", "g2g_ms": {"n": 2, "p50": 20, "p95": 20},
             "g2g_samples_ms": [0, 20]},
        ])
        self.assertEqual(rows[0][7], "20/20")


_FORK_CLASSES.update({"ScreenShareNetemCliTests": ScreenShareNetemCliTests, "ScreenShareNetemSetupTests": ScreenShareNetemSetupTests, "ScreenShareNetemSummaryTests": ScreenShareNetemSummaryTests})


if __name__ == "__main__":
    unittest.main()
