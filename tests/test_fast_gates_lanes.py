#!/usr/bin/env python3
"""Fast gates run side by side; only web lint and webviews checks (both may bun install) share a lane.

On 2026-11-22 webviews checks waited for crash-class rules in a second batch, so the gates step took the sum
of the two (157 s) instead of the longer one (93 s). These tests run fake gates that sleep and check the
wall time and the order.
"""
from __future__ import annotations

import importlib.util
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("cmux_next_fast_gates", ROOT / "scripts/ci/cmux_next_fast_gates.py")
fast_gates = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(fast_gates)


def sleeper(seconds: float, marker: Path | None = None, wait_for: Path | None = None,
            span: Path | None = None) -> list[str]:
    """A gate that sleeps, optionally fails unless WAIT_FOR exists, then writes MARKER. With SPAN it writes its
    start and end times there (time.time(), one per line), so a test reads overlap from the gates, not the wall."""
    code = "import sys, time, pathlib\n"
    if span is not None:
        code += f"start = time.time()\n"
    code += f"time.sleep({seconds})\n"
    if span is not None:
        code += f"pathlib.Path({str(span)!r}).write_text(f'{{start}}\\n{{time.time()}}\\n')\n"
    if wait_for is not None:
        code += f"sys.exit(0 if pathlib.Path({str(wait_for)!r}).exists() else 7)\n"
    if marker is not None:
        code += f"pathlib.Path({str(marker)!r}).write_text('done')\n"
    return [sys.executable, "-c", code]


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
        spec = importlib.util.spec_from_file_location("fgwc", ROOT / "scripts/ci/fast_gate_webviews_checks.py")
        checks = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(checks)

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
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            lint_done = work / "lint.done"
            lanes = fast_gates.gate_lanes([
                ("web lint", sleeper(0.6, marker=lint_done, span=work / "lint.span")),
                ("crash-class rules", sleeper(1.0, span=work / "crash.span")),
                ("webviews checks", sleeper(0.1, wait_for=lint_done)),
            ])
            results = fast_gates.run_gate_batch(lanes, work, None, work / "logs")
            lint = [float(t) for t in (work / "lint.span").read_text().split()]
            crash = [float(t) for t in (work / "crash.span").read_text().split()]
        self.assertEqual({name: result[0] for name, result in results.items()},
                         {"web lint": 0, "crash-class rules": 0, "webviews checks": 0})
        # Side by side: the two lanes' gates ran at the same time. Read from the gates' own start and end times, not
        # the wall clock: a loaded Linux runner took 2.5 s for this batch (PR 74056, 2026-12-04) while still overlapping.
        self.assertLess(crash[0], lint[1], "crash-class rules started only after web lint ended")
        self.assertLess(lint[0], crash[1], "web lint started only after crash-class rules ended")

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
