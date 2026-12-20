#!/usr/bin/env python3
"""Fast gates run side by side; only web lint and webviews checks (both may bun install) share a lane.

On 2026-11-22 webviews checks waited for crash-class rules in a second batch, so the gates step took the sum
of the two (157 s) instead of the longer one (93 s). These tests run fake gates that sleep and check the
wall time and the order.
"""
from __future__ import annotations

import os
import importlib.util
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
fast_gates = _script_module.load(ROOT / "scripts/ci/cmux_next_fast_gates.py", "cmux_next_fast_gates")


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


class WebviewsCheckTimeout(unittest.TestCase):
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
    def test_only_the_bun_gates_share_a_lane(self) -> None:
        active = [("web lint", ["a"]), ("prepush gate", ["b"]), ("crash-class rules", ["c"]),
                  ("webviews checks", ["d"])]
        lanes = fast_gates.gate_lanes(active)
        self.assertEqual([[name for name, _ in lane] for lane in lanes],
                         [["prepush gate"], ["crash-class rules"], ["web lint", "webviews checks"]])

    def test_a_shared_install_gives_every_gate_its_own_lane(self) -> None:
        active = [("web lint", ["a"]), ("webviews checks", ["d"]), ("prepush gate", ["b"])]
        lanes = fast_gates.gate_lanes(active, shared_install=True)
        self.assertEqual([[name for name, _ in lane] for lane in lanes],
                         [["web lint"], ["webviews checks"], ["prepush gate"]])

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

    def test_webviews_checks_alone_gets_its_own_lane(self) -> None:
        lanes = fast_gates.gate_lanes([("crash-class rules", ["c"]), ("webviews checks", ["d"])])
        self.assertEqual([[name for name, _ in lane] for lane in lanes],
                         [["crash-class rules"], ["webviews checks"]])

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

    def test_a_sigkill_exit_with_no_finding_is_a_kill(self) -> None:
        for code in (137, -9, 143):
            self.assertTrue(fast_gates.killed_without_finding(code, "protocol skew: checking\n"), code)

    def test_the_esbuild_crash_trace_is_a_kill(self) -> None:
        output = ("::error file=webviews/package.json,line=1,title=web bundle matrix (bundle:pages)::Killed\n"
                  "::error file=webviews/package.json,line=1,title=web bundle matrix (bundle:agent-pane)::"
                  "\tgithub.com/evanw/esbuild/internal/bundler/bundler.go:1630 +0xd65\n"
                  "::error title=webviews check:bundle-matrix (infra)::check:bundle-matrix was killed twice\n")
        self.assertTrue(fast_gates.killed_without_finding(1, output))

    def test_crash_class_rules_with_a_killed_child_is_a_kill(self) -> None:
        output = ("scripts/ci/crash-class-gate.sh: line 21: 634516 Killed                  "
                  "CHECK_CONCURRENCY_ONLY=crash-class scripts/cmux-next/check-concurrency.sh\n"
                  "::error::The lint failed without a finding this gate can read; the failure stands.\n"
                  "crash-class rules (concurrency): red for files this change touches\n")
        self.assertTrue(fast_gates.killed_without_finding(1, output))

    def test_crash_ratchet_that_did_not_run_on_a_kill_is_a_kill(self) -> None:
        output = "::error::the crash ratchet did not run on the head (exit -9, no ok line and no regression lines)\n"
        self.assertTrue(fast_gates.killed_without_finding(1, output))

    def test_a_finding_beside_a_kill_keeps_the_red(self) -> None:
        output = ("Killed\n::error::crash-class rules (selectors): the merge adds: Foo.swift: unknown selector\n")
        self.assertFalse(fast_gates.killed_without_finding(1, output))
        self.assertFalse(fast_gates.killed_without_finding(137, "::error file=a.ts,line=3,title=lint::no-unused\n"))

    def test_a_plain_failure_is_not_a_kill(self) -> None:
        self.assertFalse(fast_gates.killed_without_finding(1, "::error title=web lint::a.ts:3 no-unused\n"))
        self.assertFalse(fast_gates.killed_without_finding(1, "protocol skew: refusal\n"))
        self.assertFalse(fast_gates.killed_without_finding(0, "Killed\n"))
        self.assertFalse(fast_gates.killed_without_finding(None, "Killed\n"))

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


if __name__ == "__main__":
    unittest.main()
