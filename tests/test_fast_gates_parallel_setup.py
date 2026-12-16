#!/usr/bin/env python3
"""Parallel setup lanes, lazy base-tree export, input-gated static capabilities, and base ts-check node_modules reuse.

Run: python3 cmux/tests/test_fast_gates_parallel_setup.py -v
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import cmux_next_fast_gates as fast_gates  # noqa: E402

ENV = {
    **os.environ,
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_AUTHOR_NAME": "t",
    "GIT_AUTHOR_EMAIL": "t@example.com",
    "GIT_COMMITTER_NAME": "t",
    "GIT_COMMITTER_EMAIL": "t@example.com",
}


def sleeper(seconds: float, span: Path | None = None) -> list[str]:
    code = "import time, pathlib\nstarted = time.monotonic()\n"
    code += f"time.sleep({seconds})\n"
    if span is not None:
        code += f"pathlib.Path({str(span)!r}).write_text(f'{{started}} {{time.monotonic()}}')\n"
    return [sys.executable, "-c", code]


def read_span(path: Path) -> tuple[float, float]:
    start, end = path.read_text().split()
    return float(start), float(end)


class ParallelSetupAndInputGatingTests(unittest.TestCase):
    def test_setup_lanes_overlap_with_immediate_gates_and_start_on_completion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            setup_span = work / "setup.span"
            immediate_span = work / "immediate.span"
            deferred_span = work / "deferred.span"

            def slow_setup():
                s0 = time.monotonic()
                time.sleep(0.8)
                s1 = time.monotonic()
                setup_span.write_text(f"{s0} {s1}")
                return [[("crash ratchet", sleeper(0.1, span=deferred_span))]]

            results = fast_gates.run_gate_batch(
                [[("protocol skew", sleeper(0.8, span=immediate_span))]],
                work,
                None,
                work / "logs",
                setup_lanes=[(["crash ratchet"], slow_setup)],
            )
            self.assertEqual(
                {name: res[0] for name, res in results.items()},
                {"protocol skew": 0, "crash ratchet": 0},
            )
            setup_t0, setup_t1 = read_span(setup_span)
            imm_t0, imm_t1 = read_span(immediate_span)
            def_t0, _def_t1 = read_span(deferred_span)
            self.assertLess(imm_t0, setup_t1)
            self.assertLess(setup_t0, imm_t1)
            self.assertGreaterEqual(def_t0, setup_t1)

    def test_setup_lane_failure_reports_gate_errors_without_crashing_batch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)

            def broken_setup():
                raise RuntimeError("export failed")

            results = fast_gates.run_gate_batch(
                [[("protocol skew", sleeper(0.05))]],
                work,
                None,
                work / "logs",
                setup_lanes=[(["crash ratchet", "crash-class rules"], broken_setup)],
            )
            self.assertEqual(results["protocol skew"][0], 0)
            self.assertEqual(results["crash ratchet"][0], 127)
            self.assertIn("export failed", results["crash ratchet"][2])
            self.assertEqual(results["crash-class rules"][0], 127)

    def test_static_capabilities_inputs_changed_gates_on_declared_inputs(self) -> None:
        repo = Path("/unused")
        self.assertFalse(
            fast_gates.static_capabilities_inputs_changed(
                repo, "a" * 40, "b" * 40, changed=["webviews/src/app.tsx", "Packages/macOS/Foo.swift"]
            )
        )
        self.assertTrue(
            fast_gates.static_capabilities_inputs_changed(
                repo, "a" * 40, "b" * 40, changed=["plans/cmux-next/daemon-capabilities.json"]
            )
        )
        self.assertTrue(
            fast_gates.static_capabilities_inputs_changed(
                repo, "a" * 40, "b" * 40, changed=["cmux-tui/crates/cmux-tui-core/src/server/capabilities.rs"]
            )
        )
        self.assertTrue(
            fast_gates.static_capabilities_inputs_changed(
                repo, "a" * 40, "b" * 40, changed=["scripts/cmux-next/daemon_capability_needs.py"]
            )
        )
        self.assertIn("static capabilities", fast_gates.SKIPPED)

    def test_export_tree_streams_selected_paths_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            out = Path(tmp) / "out"
            repo.mkdir()
            out.mkdir()
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True, env=ENV)
            for rel, body in (
                ("Packages/a.swift", "struct A {}\n"),
                ("scripts/cmux-next/s.py", "print(1)\n"),
                ("cmux-tui/crates/x/src/lib.rs", "pub fn x() {}\n"),
            ):
                p = repo / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=ENV)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True, env=ENV)

            fast_gates.export_tree(repo, "HEAD", out, paths=fast_gates.CRASH_CLASS_TREE_PATHS)
            self.assertTrue((out / "Packages/a.swift").is_file())
            self.assertTrue((out / "scripts/cmux-next/s.py").is_file())
            self.assertFalse((out / "cmux-tui/crates/x/src/lib.rs").exists())

    def test_pure_install_step_detection_keeps_build_steps(self) -> None:
        self.assertTrue(fast_gates._is_pure_install_step("bun install --frozen-lockfile"))
        self.assertTrue(fast_gates._is_pure_install_step("npm ci --no-audit --no-fund"))
        self.assertFalse(
            fast_gates._is_pure_install_step(
                "cd ../../bindings/typescript && npm ci --no-audit --no-fund && npm run build"
            )
        )
        self.assertFalse(fast_gates._is_pure_install_step("cd ../../bindings/typescript && npm run build"))


if __name__ == "__main__":
    unittest.main()
