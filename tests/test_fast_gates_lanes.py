#!/usr/bin/env python3
"""Fast gates run side by side; only web lint and webviews checks (both may bun install) share a lane.

On 2026-11-22 webviews checks waited for crash-class rules in a second batch, so the gates step took the sum
of the two (157 s) instead of the longer one (93 s). These tests run fake gates that sleep and check the
wall time and the order.
"""
from __future__ import annotations

import multiprocessing
import os
import importlib.util
import subprocess
import sys
import tempfile
import time
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, os.path.dirname(str(ROOT / "scripts/ci/cmux_next_fast_gates.py")))
import cmux_next_fast_gates as fast_gates  # noqa: E402  # by name: one module object per file (tests/test_script_module_loads.py)


def load_head_webview_checks():
    """Load the implementation from this checkout's HEAD, below ci-stable's overlay."""
    source = subprocess.run(
        ["git", "show", "HEAD:scripts/ci/fast_gate_webviews_checks.py"],
        cwd=ROOT,
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    with tempfile.NamedTemporaryFile(
        "w", encoding="utf-8", suffix=".py", dir=ROOT / "scripts/ci", delete=False
    ) as source_file:
        source_file.write(source)
        source_path = Path(source_file.name)
    try:
        spec = importlib.util.spec_from_file_location("fast_gate_webviews_checks_head", source_path)
        if spec is None or spec.loader is None:
            raise AssertionError(f"could not load {source_path}")
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        return module
    finally:
        source_path.unlink(missing_ok=True)


def sleeper(seconds: float, marker: Path | None = None, wait_for: Path | None = None,
            span: Path | None = None) -> list[str]:
    """A gate that sleeps, optionally fails unless WAIT_FOR exists, then writes MARKER. With SPAN it writes its
    start and end on the system's monotonic clock (one clock for every process on the host) there."""
    code = "import sys, time, pathlib\n"
    code += "started = time.monotonic()\n"
    code += f"time.sleep({seconds})\n"
    if span is not None:
        code += f"pathlib.Path({str(span)!r}).write_text(f'{{started}} {{time.monotonic()}}')\n"
    if wait_for is not None:
        code += f"sys.exit(0 if pathlib.Path({str(wait_for)!r}).exists() else 7)\n"
    if marker is not None:
        code += f"pathlib.Path({str(marker)!r}).write_text('done')\n"
    return [sys.executable, "-c", code]


def read_span(path: Path) -> tuple[float, float]:
    start, end = path.read_text().split()
    return float(start), float(end)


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


class WebviewsCheckTimeout(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is WebviewsCheckTimeout:
            _ensure_fork_pool()

    @_fork_case("WebviewsCheckTimeout")
    def test_hung_check_is_terminated_with_a_diagnostic(self):
        checks = load_head_webview_checks()
        if not hasattr(checks, "WEBVIEWS_CHECK_TIMEOUT_SECONDS"):
            self.skipTest("ci-infra/stable replaces the generated copy in land-gates")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            webviews = root / "webviews"
            webviews.mkdir()
            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_bun = fake_bin / "bun"
            fake_bun.write_text("#!/bin/sh\nsleep 30\n")
            fake_bun.chmod(0o755)
            started = time.monotonic()
            with mock.patch.dict(os.environ, {"PATH": f"{fake_bin}:{os.environ['PATH']}",
                                               "WEBVIEWS_CHECK_TIMEOUT_SECONDS": "1"}):
                code, output = checks.run_check_now(webviews, "check:fixed-waits")
            elapsed = time.monotonic() - started

        self.assertEqual(code, 124)
        self.assertIn("webviews check:fixed-waits timed out after 1s; terminated its process group", output)
        self.assertLess(elapsed, 5)


class GateLanes(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is GateLanes:
            _ensure_fork_pool()

    @_fork_case("GateLanes")
    def test_only_the_bun_gates_share_a_lane(self) -> None:
        active = [("web lint", ["a"]), ("prepush gate", ["b"]), ("crash-class rules", ["c"]),
                  ("webviews checks", ["d"])]
        lanes = fast_gates.gate_lanes(active)
        self.assertEqual([[name for name, _ in lane] for lane in lanes],
                         [["prepush gate"], ["crash-class rules"], ["web lint", "webviews checks"]])

    @_fork_case("GateLanes")
    def test_a_shared_install_gives_every_gate_its_own_lane(self) -> None:
        active = [("web lint", ["a"]), ("webviews checks", ["d"]), ("prepush gate", ["b"])]
        lanes = fast_gates.gate_lanes(active, shared_install=True)
        self.assertEqual([[name for name, _ in lane] for lane in lanes],
                         [["web lint"], ["webviews checks"], ["prepush gate"]])

    @_fork_case("GateLanes")
    def test_every_check_left_to_web_lint_is_a_webviews_check_web_lint_runs(self) -> None:
        import json  # noqa: PLC0415
        sys.path.insert(0, os.path.dirname(str(ROOT / "scripts/ci/fast_gate_webviews_checks.py")))
        import fast_gate_webviews_checks as checks  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)

        pieces = json.loads((ROOT / "webviews/package.json")
                            .read_text())["scripts"]["check:pieces"]
        for name in fast_gates.WEB_LINT_RUNS:
            self.assertIn(name, checks.CHECKS)
            self.assertIn(f"bun run {name}", pieces)
        self.assertNotIn("typecheck", fast_gates.WEB_LINT_RUNS)
        self.assertNotIn("check:bundle-matrix", fast_gates.WEB_LINT_RUNS)

    @_fork_case("GateLanes")
    def test_webviews_checks_alone_gets_its_own_lane(self) -> None:
        lanes = fast_gates.gate_lanes([("crash-class rules", ["c"]), ("webviews checks", ["d"])])
        self.assertEqual([[name for name, _ in lane] for lane in lanes],
                         [["crash-class rules"], ["webviews checks"]])

    @_fork_case("GateLanes")
    def test_lanes_overlap_and_a_lane_runs_in_order(self) -> None:
        # Each gate's own start and end, not the batch's wall time: on a busy runner three Python starts once took
        # 1.507 s against a 1.5 s bound (#75986's pr pipeline / linux, 2026-12-06), though the lanes overlapped.
        # Each sleep is 1.5 s, so the two lanes overlap unless one Python start lags the other by over 1.5 s.
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            lint_done = work / "lint.done"
            spans = {name: work / f"{name}.span" for name in ("web lint", "crash-class rules", "webviews checks")}
            lanes = fast_gates.gate_lanes([
                ("web lint", sleeper(1.5, marker=lint_done, span=spans["web lint"])),
                ("crash-class rules", sleeper(1.5, span=spans["crash-class rules"])),
                ("webviews checks", sleeper(0.1, wait_for=lint_done, span=spans["webviews checks"])),
            ])
            results = fast_gates.run_gate_batch(lanes, work, None, work / "logs")
            # The exit codes first: a gate that never ran fails here, by name, not as a missing span file.
            self.assertEqual({name: result[0] for name, result in results.items()},
                             {"web lint": 0, "crash-class rules": 0, "webviews checks": 0})
            lint, crash, webviews = (read_span(spans[name])
                                     for name in ("web lint", "crash-class rules", "webviews checks"))
        # Side by side: crash-class rules runs while web lint does (one batch, not the sum of two).
        self.assertLess(crash[0], lint[1])
        self.assertLess(lint[0], crash[1])
        # In order within a lane: webviews checks starts after web lint ended.
        self.assertGreaterEqual(webviews[0], lint[1])

    @_fork_case("GateLanes")
    def test_deadline_stops_running_gates_and_skips_the_rest_of_a_lane(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            lanes = fast_gates.gate_lanes([("web lint", sleeper(30)), ("webviews checks", sleeper(0))])
            results = fast_gates.run_gate_batch(lanes, work, time.monotonic() + 0.5, work / "logs")
        self.assertIsNone(results["web lint"][0])
        self.assertNotIn("webviews checks", results)


class KilledGates(unittest.TestCase):
    """A gate the host killed has no verdict: "<gate> (infra)", never "fast gates: <gate>" (helper L's push,
    2026-12-01: every red gate was a kill, and the push was held as red)."""

    @classmethod
    def setUpClass(cls):
        if cls is KilledGates:
            _ensure_fork_pool()


    @_fork_case("KilledGates")
    def test_a_sigkill_exit_with_no_finding_is_a_kill(self) -> None:
        for code in (137, -9, 143):
            self.assertTrue(fast_gates.killed_without_finding(code, "protocol skew: checking\n"), code)

    @_fork_case("KilledGates")
    def test_the_esbuild_crash_trace_is_a_kill(self) -> None:
        output = ("::error file=webviews/package.json,line=1,title=web bundle matrix (bundle:pages)::Killed\n"
                  "::error file=webviews/package.json,line=1,title=web bundle matrix (bundle:agent-pane)::"
                  "\tgithub.com/evanw/esbuild/internal/bundler/bundler.go:1630 +0xd65\n"
                  "::error title=webviews check:bundle-matrix (infra)::check:bundle-matrix was killed twice\n")
        self.assertTrue(fast_gates.killed_without_finding(1, output))

    @_fork_case("KilledGates")
    def test_crash_class_rules_with_a_killed_child_is_a_kill(self) -> None:
        output = ("scripts/ci/crash-class-gate.sh: line 21: 634516 Killed                  "
                  "CHECK_CONCURRENCY_ONLY=crash-class scripts/cmux-next/check-concurrency.sh\n"
                  "::error::The lint failed without a finding this gate can read; the failure stands.\n"
                  "crash-class rules (concurrency): red for files this change touches\n")
        self.assertTrue(fast_gates.killed_without_finding(1, output))

    @_fork_case("KilledGates")
    def test_crash_ratchet_that_did_not_run_on_a_kill_is_a_kill(self) -> None:
        output = "::error::the crash ratchet did not run on the head (exit -9, no ok line and no regression lines)\n"
        self.assertTrue(fast_gates.killed_without_finding(1, output))

    @_fork_case("KilledGates")
    def test_a_finding_beside_a_kill_keeps_the_red(self) -> None:
        output = ("Killed\n::error::crash-class rules (selectors): the merge adds: Foo.swift: unknown selector\n")
        self.assertFalse(fast_gates.killed_without_finding(1, output))
        self.assertFalse(fast_gates.killed_without_finding(137, "::error file=a.ts,line=3,title=lint::no-unused\n"))

    @_fork_case("KilledGates")
    def test_a_plain_failure_is_not_a_kill(self) -> None:
        self.assertFalse(fast_gates.killed_without_finding(1, "::error title=web lint::a.ts:3 no-unused\n"))
        self.assertFalse(fast_gates.killed_without_finding(1, "protocol skew: refusal\n"))
        self.assertFalse(fast_gates.killed_without_finding(0, "Killed\n"))
        self.assertFalse(fast_gates.killed_without_finding(None, "Killed\n"))

    @_fork_case("KilledGates")
    def test_run_names_a_killed_gate_infra_and_demotes_its_errors(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            code = ("import os, sys\n"
                    "print('::error file=x/package.json,line=1,title=web bundle matrix (bundle:a)::"
                    "\\tgithub.com/evanw/esbuild/internal/bundler/bundler.go:1630 +0xd65', flush=True)\n"
                    "os._exit(137)\n")
            results = fast_gates.run_gate_batch([[("protocol skew", [sys.executable, "-c", code])]], work, None,
                                                work / "logs")
        rc, _seconds, output, _cpu = results["protocol skew"]
        self.assertEqual(rc, 137)
        self.assertTrue(fast_gates.killed_without_finding(rc, output))


_FORK_CLASSES.update({"WebviewsCheckTimeout": WebviewsCheckTimeout, "GateLanes": GateLanes, "KilledGates": KilledGates})


if __name__ == "__main__":
    unittest.main()
