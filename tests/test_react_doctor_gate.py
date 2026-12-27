#!/usr/bin/env python3
"""The React Doctor ratchet reports an added error as a warning (fails only with --strict), and routes by changed paths.

Runs scripts/ci/react_doctor_gate.py's main on stand-in JSON reports (the shape
React Doctor 0.9 writes with --json) and a temporary baseline, so no scan runs.
"""
import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "ci"))
import react_doctor_gate as gate  # noqa: E402


def diag(path, rule, severity="error", line=3):
    return {"id": f"{path}::{line}:1::react-doctor/{rule}::abc", "filePath": path, "plugin": "react-doctor",
            "rule": rule, "severity": severity, "line": line, "column": 1, "message": "m", "help": "h"}


def report(*diagnostics):
    return {"ok": True, "reactDetected": True, "diagnostics": list(diagnostics)}


class GateTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.baseline = os.path.join(self.tmp, "baseline.json")
        self.reports = os.path.join(self.tmp, "reports")
        os.makedirs(self.reports)
        patcher = mock.patch.object(gate, "BASELINE", self.baseline)
        patcher.start()
        self.addCleanup(patcher.stop)
        env = mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "", "GITHUB_STEP_SUMMARY": ""})
        env.start()
        self.addCleanup(env.stop)

    def write(self, project, data):
        with open(os.path.join(self.reports, gate.report_name(project) + ".json"), "w") as handle:
            json.dump(data, handle)

    def run_gate(self, *args):
        return self.run_lenient("--strict", *args)

    def run_lenient(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = gate.main(["--from-json-dir", self.reports, "--project", "webviews", *args])
        return code, out.getvalue()

    def test_old_errors_pass_and_a_new_one_fails(self):
        self.write("webviews", report(diag("src/a.tsx", "no-ref-current-in-render"), diag("src/a.tsx", "x", "warning")))
        self.assertEqual(self.run_gate("--update-baseline")[0], 0)
        self.assertEqual(self.run_gate()[0], 0)
        self.write("webviews", report(diag("src/a.tsx", "no-ref-current-in-render"),
                                      diag("src/a.tsx", "no-ref-current-in-render", line=9)))
        code, out = self.run_gate()
        self.assertEqual(code, 1)
        self.assertIn("webviews/src/a.tsx:9", out)

    def test_a_new_file_must_be_clean_and_warnings_never_fail(self):
        self.write("webviews", report())
        self.run_gate("--update-baseline")
        self.write("webviews", report(*[diag("src/b.tsx", "w", "warning")] * 5))
        self.assertEqual(self.run_gate()[0], 0)
        self.write("webviews", report(diag("src/b.tsx", "effect-needs-cleanup")))
        self.assertEqual(self.run_gate()[0], 1)

    def test_a_fix_passes_and_says_to_lower_the_baseline(self):
        self.write("webviews", report(diag("src/a.tsx", "r"), diag("src/a.tsx", "r", line=5)))
        self.run_gate("--update-baseline")
        self.write("webviews", report(diag("src/a.tsx", "r")))
        code, out = self.run_gate()
        self.assertEqual(code, 0)
        self.assertIn("--update-baseline", out)

    def test_a_failed_scan_fails(self):
        self.write("webviews", {"ok": False, "reactDetected": False, "error": "boom", "diagnostics": []})
        self.assertEqual(self.run_gate()[0], 1)

    def test_by_default_an_added_error_is_a_warning_and_passes(self):
        # Leo, 2026-11-20: "Why is lint even stopping stuff instead of just being oops".
        self.write("webviews", report())
        self.run_gate("--update-baseline")
        self.write("webviews", report(diag("src/b.tsx", "effect-needs-cleanup", line=7)))
        summary = os.path.join(self.tmp, "summary.md")
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true", "GITHUB_STEP_SUMMARY": summary}), \
                mock.patch.object(gate, "GITHUB", True):
            code, out = self.run_lenient()
        self.assertEqual(code, 0, out)
        self.assertIn("::warning file=webviews/src/b.tsx,line=7,", out)
        self.assertNotIn("::error", out)
        with open(summary) as handle:
            self.assertIn("Passed with findings", handle.read())

    def test_by_default_a_failed_scan_is_a_warning(self):
        self.write("webviews", {"ok": False, "reactDetected": False, "error": "boom", "diagnostics": []})
        # Off Actions output (CI sets GITHUB_ACTIONS, which turns the line into a ::warning annotation).
        with mock.patch.object(gate, "GITHUB", False):
            code, out = self.run_lenient()
        self.assertEqual(code, 0, out)
        self.assertIn("warning: webviews", out)
        with mock.patch.object(gate, "GITHUB", True):
            code, out = self.run_lenient()
        self.assertEqual(code, 0, out)
        self.assertIn("::warning title=React Doctor::webviews", out)

    def test_routing(self):
        self.assertEqual(gate.select_projects(["webviews/src/x.tsx", "README.md"]), ["webviews"])
        self.assertEqual(gate.select_projects(["cmux-tui/frontends/web/src/a.tsx"]), ["cmux-tui/frontends/web"])
        self.assertEqual(gate.select_projects(["cmux-tui/src/main.rs", "web-other/x"]), [])
        self.assertEqual(gate.select_projects(["scripts/react-doctor/package.json"]), gate.PROJECTS)

    def test_scan_passes_no_warnings_by_default_and_honors_opt_in(self):
        seen_cmds = []
        proj_dir = os.path.join(self.tmp, "repo", "webviews")
        os.makedirs(os.path.join(proj_dir, "node_modules"))

        def fake_run(cmd, cwd=None, env=None, capture_output=False, text=False, timeout=None):
            seen_cmds.append(list(cmd))
            out_path = cmd[cmd.index("--json-out") + 1]
            with open(out_path, "w") as handle:
                json.dump(report(), handle)
            return mock.Mock(returncode=0, stdout="", stderr="")

        with mock.patch.object(gate, "REPO", os.path.join(self.tmp, "repo")), \
                mock.patch.object(gate, "run_bounded", side_effect=fake_run):
            with mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop("CMUX_REACT_DOCTOR_INCLUDE_WARNINGS", None)
                gate.scan("/fake/react-doctor", "webviews", self.reports)
            with mock.patch.dict(os.environ, {"CMUX_REACT_DOCTOR_INCLUDE_WARNINGS": "1"}):
                gate.scan("/fake/react-doctor", "webviews", self.reports)

        self.assertIn("--no-warnings", seen_cmds[0])
        self.assertNotIn("--no-warnings", seen_cmds[1])

    def test_parallel_preinstall_and_scan_preserve_order(self):
        import threading
        repo_dir = os.path.join(self.tmp, "repo")
        tool_dir = os.path.join(repo_dir, "scripts", "react-doctor")
        os.makedirs(tool_dir)
        for p in ("webviews", "web"):
            os.makedirs(os.path.join(repo_dir, p))

        install_barrier = threading.Barrier(3, timeout=5)
        scan_barrier = threading.Barrier(2, timeout=5)

        def fake_install(directory):
            install_barrier.wait()
            if directory == tool_dir:
                bin_dir = os.path.join(tool_dir, "node_modules", ".bin")
                os.makedirs(bin_dir, exist_ok=True)
                with open(os.path.join(bin_dir, "react-doctor"), "w") as handle:
                    handle.write("#!/bin/sh\n")
            else:
                os.makedirs(os.path.join(directory, "node_modules"), exist_ok=True)

        def fake_scan(binary, project, out_dir):
            scan_barrier.wait()
            out_path = os.path.join(out_dir, gate.report_name(project) + ".json")
            with open(out_path, "w") as handle:
                json.dump(report(), handle)
            return out_path

        out = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_install", side_effect=fake_install), \
                mock.patch.object(gate, "scan", side_effect=fake_scan), \
                mock.patch.dict(os.environ, {"CMUX_REACT_DOCTOR_JOBS": "4"}), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = gate.main(["--project", "webviews", "--project", "web", "--out-dir", self.reports])

        self.assertEqual(code, 0, out.getvalue())
        text = out.getvalue()
        self.assertLess(text.index("react-doctor: webviews:"), text.index("react-doctor: web:"))


if __name__ == "__main__":
    unittest.main()
