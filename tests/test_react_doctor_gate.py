#!/usr/bin/env python3
"""The React Doctor ratchet reports an added error as a warning (fails only with --strict), and routes by changed paths.

Runs scripts/ci/react_doctor_gate.py's main on stand-in JSON reports (the shape
React Doctor 0.9 writes with --json) and a temporary baseline, so no scan runs.
"""
import contextlib
import hashlib
import io
import json
import os
import shutil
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
        self.addCleanup(shutil.rmtree, self.tmp, True)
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
        extra = () if "--out-dir" in args else ("--out-dir", os.path.join(self.tmp, "out"))
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = gate.main(["--from-json-dir", self.reports, "--project", "webviews", *extra, *args])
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


    def test_select_projects_hash_matches_controller_pin(self):
        import hashlib
        with open(gate.__file__, encoding="utf-8") as handle:
            gate_src = handle.read()
        loc = gate_src.index("def select_projects(")
        body = gate_src[loc:]
        pos = 0
        while True:
            nl = body.find("\n", pos)
            if nl < 0:
                break
            nxt = nl + 1
            if nxt < len(body) and body[nxt] not in " \t\n\r\f":
                body = body[:nxt]
                break
            pos = nxt
        got = hashlib.sha256(body.rstrip("\n ").encode("utf-8")).hexdigest()
        self.assertEqual(got, "ab2d52c9347984ea9c774bcf1c48551fe8da54ac2b399ab1a20debc38e178e80")

    def test_changed_from_scopes_scan_to_modified_source_files(self):
        repo_dir = os.path.join(self.tmp, "repo")
        tool_dir = os.path.join(repo_dir, "scripts", "react-doctor")
        os.makedirs(os.path.join(tool_dir, "node_modules", ".bin"))
        with open(os.path.join(tool_dir, "node_modules", ".bin", "react-doctor"), "w") as handle:
            handle.write("#!/bin/sh\n")
        os.makedirs(os.path.join(repo_dir, "webviews", "node_modules"))
        os.makedirs(os.path.join(repo_dir, "webviews", "src"))
        with open(os.path.join(repo_dir, "webviews", "src", "a.tsx"), "w") as handle:
            handle.write("export const A = () => null;\n")
        with open(os.path.join(repo_dir, "webviews", "package.json"), "w") as handle:
            json.dump({"dependencies": {"react": "19.0.0"}}, handle)
        with open(self.baseline, "w") as handle:
            json.dump({"projects": {"webviews": {
                "src/a.tsx::react-doctor/no-ref-current-in-render": 1,
                "src/untouched.tsx::react-doctor/no-ref-current-in-render": 9,
            }}}, handle)

        seen_cmds = []

        def fake_run(cmd, cwd=None, env=None, capture_output=False, text=False, timeout=None):
            if cmd[:2] == ["git", "diff"]:
                return mock.Mock(returncode=0, stdout="M\0webviews/src/a.tsx\0", stderr="")
            seen_cmds.append(list(cmd))
            out_path = cmd[cmd.index("--json-out") + 1]
            with open(out_path, "w") as handle:
                json.dump(report(diag("src/a.tsx", "no-ref-current-in-render")), handle)
            return mock.Mock(returncode=0, stdout="", stderr="")

        out = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_bounded", side_effect=fake_run), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = gate.main(["--strict", "--changed-from", "abc123", "--out-dir", self.reports])

        self.assertEqual(code, 0, out.getvalue())
        self.assertEqual(len(seen_cmds), 1)
        self.assertIn("src/a.tsx", seen_cmds[0])
        self.assertNotIn(".", seen_cmds[0])
        # Untouched baseline rows must not be falsely reported as fixed.
        self.assertNotIn("--update-baseline", out.getvalue())
        self.assertIn("1 errors (baseline 1)", out.getvalue())

    def test_changed_from_detects_new_error_and_lowered_scoped_file(self):
        repo_dir = os.path.join(self.tmp, "repo")
        tool_dir = os.path.join(repo_dir, "scripts", "react-doctor")
        os.makedirs(os.path.join(tool_dir, "node_modules", ".bin"))
        with open(os.path.join(tool_dir, "node_modules", ".bin", "react-doctor"), "w") as handle:
            handle.write("#!/bin/sh\n")
        os.makedirs(os.path.join(repo_dir, "webviews", "node_modules"))
        os.makedirs(os.path.join(repo_dir, "webviews", "src"))
        with open(os.path.join(repo_dir, "webviews", "src", "a.tsx"), "w") as handle:
            handle.write("export const A = () => null;\n")
        with open(self.baseline, "w") as handle:
            json.dump({"projects": {"webviews": {
                "src/a.tsx::react-doctor/no-ref-current-in-render": 1,
                "src/untouched.tsx::react-doctor/no-ref-current-in-render": 5,
            }}}, handle)

        def fake_run(cmd, cwd=None, env=None, capture_output=False, text=False, timeout=None):
            if cmd[:2] == ["git", "diff"]:
                return mock.Mock(returncode=0, stdout="M\0webviews/src/a.tsx\0", stderr="")
            out_path = cmd[cmd.index("--json-out") + 1]
            with open(out_path, "w") as handle:
                json.dump(report(
                    diag("src/a.tsx", "no-ref-current-in-render", line=3),
                    diag("src/a.tsx", "no-ref-current-in-render", line=9),
                ), handle)
            return mock.Mock(returncode=0, stdout="", stderr="")

        out = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_bounded", side_effect=fake_run), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = gate.main(["--strict", "--changed-from", "abc123", "--out-dir", self.reports])

        self.assertEqual(code, 1, out.getvalue())
        self.assertIn("webviews/src/a.tsx:9", out.getvalue())

    def test_changed_from_falls_back_to_full_scan_on_config_security_or_motion_css(self):
        repo_dir = os.path.join(self.tmp, "repo")
        os.makedirs(os.path.join(repo_dir, "webviews", "src"))
        with open(os.path.join(repo_dir, "webviews", "src", "a.tsx"), "w") as handle:
            handle.write("export const A = () => null;\n")
        with open(os.path.join(repo_dir, "webviews", "package.json"), "w") as handle:
            json.dump({"dependencies": {"react": "19.0.0"}}, handle)

        with mock.patch.object(gate, "REPO", repo_dir):
            self.assertIsNone(gate.plan_project_scope("webviews", [("M", "package.json")], ["webviews/package.json"]))
            self.assertIsNone(gate.plan_project_scope("webviews", [("M", "vite.config.ts")], ["webviews/vite.config.ts"]))
            self.assertIsNone(gate.plan_project_scope("webviews", [("M", "reactCompiler.mjs")], ["webviews/reactCompiler.mjs"]))
            self.assertIsNone(gate.plan_project_scope("webviews", [("M", ".oxlintrc.json")], ["webviews/.oxlintrc.json"]))
            self.assertIsNone(gate.plan_project_scope("webviews", [("M", "src/schema.sql")], ["webviews/src/schema.sql"]))
            self.assertIsNone(gate.plan_project_scope("webviews", [("M", "src/a.tsx")], ["scripts/react-doctor/package.json", "webviews/src/a.tsx"]))
            with mock.patch.dict(os.environ, {"CMUX_REACT_DOCTOR_FULL_SCAN": "1"}):
                self.assertIsNone(gate.plan_project_scope("webviews", [("M", "src/a.tsx")], ["webviews/src/a.tsx"]))

            # CSS is safe to skip when no motion library is installed, but falls back when framer-motion is present.
            css_scope = gate.plan_project_scope("webviews", [("M", "src/a.css")], ["webviews/src/a.css"])
            self.assertEqual(css_scope, {"lint_files": [], "scoped_files": set()})
            with open(os.path.join(repo_dir, "webviews", "package.json"), "w") as handle:
                json.dump({"dependencies": {"react": "19.0.0", "framer-motion": "11.0.0"}}, handle)
            self.assertIsNone(gate.plan_project_scope("webviews", [("M", "src/a.css")], ["webviews/src/a.css"]))

    def test_changed_from_skips_install_and_scan_for_css_and_deleted_files(self):
        repo_dir = os.path.join(self.tmp, "repo")
        tool_dir = os.path.join(repo_dir, "scripts", "react-doctor")
        os.makedirs(os.path.join(repo_dir, "webviews"))
        with open(os.path.join(repo_dir, "webviews", "package.json"), "w") as handle:
            json.dump({"dependencies": {"react": "19.0.0"}}, handle)
        with open(self.baseline, "w") as handle:
            json.dump({"projects": {"webviews": {
                "src/old.tsx::react-doctor/no-ref-current-in-render": 2,
                "src/keep.tsx::react-doctor/no-ref-current-in-render": 5,
            }}}, handle)

        def fake_run(cmd, cwd=None, env=None, capture_output=False, text=False, timeout=None):
            self.assertEqual(cmd[:2], ["git", "diff"])
            return mock.Mock(returncode=0, stdout="D\0webviews/src/old.tsx\0M\0webviews/src/style.css\0", stderr="")

        out = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_install", side_effect=AssertionError("must not install")), \
                mock.patch.object(gate, "run_bounded", side_effect=fake_run), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = gate.main(["--strict", "--changed-from", "abc123", "--out-dir", self.reports])

        self.assertEqual(code, 0, out.getvalue())
        self.assertIn("2 baseline error(s) fixed", out.getvalue())

    def test_load_report_rejects_skipped_lint_and_accepts_empty_scoped_diff(self):
        skipped_path = os.path.join(self.reports, "skipped.json")
        with open(skipped_path, "w") as handle:
            json.dump({
                "ok": True, "reactDetected": True, "diagnostics": [],
                "projects": [{"skippedChecks": ["lint"], "skippedCheckReasons": {"lint": "60s budget exceeded"}}],
            }, handle)
        with self.assertRaises(RuntimeError):
            gate.load_report(skipped_path)

        empty_diff = os.path.join(self.reports, "empty_diff.json")
        with open(empty_diff, "w") as handle:
            json.dump({"ok": True, "mode": "diff", "projects": [], "diagnostics": []}, handle)
        with self.assertRaises(RuntimeError):
            gate.load_report(empty_diff, scoped=False)
        self.assertTrue(gate.load_report(empty_diff, scoped=True)["ok"])


class _FakePrismdReactDoctorServer:
    """Minimal AF_UNIX HTTP server speaking the prismd /v1/ac/{has,scope/digest} contract."""

    def __init__(self, sock_path: str) -> None:
        import http.server
        import socketserver
        import threading

        self.sock_path = sock_path
        self.store: dict[str, bytes] = {}
        self.has_calls: list[list[str]] = []
        self.put_headers: list[tuple[str, str | None]] = []
        parent = self

        class _Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):  # noqa: ARG002
                return

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                keys = body.get("keys", [])
                parent.has_calls.append(list(keys))
                present = [k for k in keys if k in parent.store]
                out = json.dumps({"present": present}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def do_GET(self):
                prefix = "/v1/ac/"
                key = self.path[len(prefix):] if self.path.startswith(prefix) else self.path
                val = parent.store.get(key)
                if val is None:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(val)))
                self.end_headers()
                self.wfile.write(val)

            def do_PUT(self):
                prefix = "/v1/ac/"
                key = self.path[len(prefix):] if self.path.startswith(prefix) else self.path
                length = int(self.headers.get("Content-Length", "0"))
                parent.store[key] = self.rfile.read(length)
                parent.put_headers.append((key, self.headers.get("X-Prism-TTL-Seconds")))
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

        class _UnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            allow_reuse_address = True
            daemon_threads = True

        self._srv = _UnixHTTPServer(sock_path, _Handler)
        self._thread = threading.Thread(target=self._srv.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=2)


def _git_commit_all(repo_dir: str, message: str) -> None:
    import subprocess as _sp

    _sp.run(["git", "-C", repo_dir, "add", "-A"], check=True)
    _sp.run(
        [
            "git",
            "-C",
            repo_dir,
            "-c",
            "user.name=test",
            "-c",
            "user.email=test@example.com",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-q",
            "-m",
            message,
        ],
        check=True,
    )


class PrismActionCacheTest(unittest.TestCase):
    def setUp(self):
        self.td = tempfile.TemporaryDirectory(dir="/tmp", prefix="rd-prism-")
        self.addCleanup(self.td.cleanup)
        self.baseline = os.path.join(self.td.name, "baseline.json")
        with open(self.baseline, "w", encoding="utf-8") as handle:
            json.dump({"projects": {}}, handle)
        self._bp = mock.patch.object(gate, "BASELINE", self.baseline)
        self._bp.start()
        self.addCleanup(self._bp.stop)
        self._ep = mock.patch.dict(os.environ, {
            "GITHUB_ACTIONS": "",
            "GITHUB_STEP_SUMMARY": "",
            "CMUX_CI_SHARED_CACHE_DIR": "",
            "CMUX_CI_CACHE_DIR": "",
            "CMUX_REACT_DOCTOR_NO_DISK_CACHE": "",
        })
        self._ep.start()
        self.addCleanup(self._ep.stop)

    def _make_repo(self, files: dict[str, str]) -> tuple[str, str]:
        import subprocess as _sp

        repo_dir = os.path.join(self.td.name, "repo")
        os.makedirs(repo_dir, exist_ok=True)
        all_files = {
            ".gitignore": "node_modules/\n__pycache__/\n*.pyc\n",
            "scripts/react-doctor/package.json": json.dumps({"devDependencies": {"react-doctor": "0.9.0"}}),
            **files,
        }
        for rel, content in all_files.items():
            full = os.path.join(repo_dir, rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as handle:
                handle.write(content)
        _sp.run(["git", "-C", repo_dir, "init", "-q"], check=True)
        _git_commit_all(repo_dir, "initial")
        tool_dir = os.path.join(repo_dir, "scripts", "react-doctor")
        return repo_dir, tool_dir

    def _make_fake_binary_and_node_modules(self, repo_dir: str, tool_dir: str, projects: list[str]) -> None:
        bin_dir = os.path.join(tool_dir, "node_modules", ".bin")
        os.makedirs(bin_dir, exist_ok=True)
        with open(os.path.join(bin_dir, "react-doctor"), "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\n")
        for proj in projects:
            os.makedirs(os.path.join(repo_dir, proj, "node_modules"), exist_ok=True)

    def _start_prismd(self) -> _FakePrismdReactDoctorServer:
        sock_td = tempfile.TemporaryDirectory(dir="/tmp", prefix="rd-sock-")
        self.addCleanup(sock_td.cleanup)
        srv = _FakePrismdReactDoctorServer(os.path.join(sock_td.name, "p.sock"))
        self.addCleanup(srv.close)
        return srv

    def test_full_scan_cold_warm_cross_commit_and_skips_install(self):
        repo_dir, tool_dir = self._make_repo({
            "webviews/package.json": json.dumps({"dependencies": {"react": "19.0.0"}}),
            "webviews/src/a.tsx": "export const A = () => null;\n",
            "web/package.json": json.dumps({"dependencies": {"react": "19.0.0"}}),
            "web/src/b.tsx": "export const B = () => null;\n",
        })
        self._make_fake_binary_and_node_modules(repo_dir, tool_dir, ["webviews", "web"])
        srv = self._start_prismd()
        env = {
            "PRISM_DAEMON_SOCKET": srv.sock_path,
            "CMUX_PRISMD_DISABLE": "",
            "CMUX_PRISM_DAEMON": "",
            "CMUX_REACT_DOCTOR_NO_PRISM_CACHE": "",
            "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
        }
        scanned = []

        def fake_scan(binary, project, out_dir, files=None):
            scanned.append((project, files))
            out_path = os.path.join(out_dir, gate.report_name(project) + ".json")
            data = report(diag("src/a.tsx", "r1")) if project == "webviews" else report()
            with open(out_path, "w", encoding="utf-8") as handle:
                json.dump(data, handle)
            return out_path

        # Baseline allows webviews' 1 diagnostic initially.
        with open(self.baseline, "w", encoding="utf-8") as handle:
            json.dump({"projects": {"webviews": {"src/a.tsx::react-doctor/r1": 1}}}, handle)

        # 1. Cold run: scans both projects, populates 2 compressed reports with 7-day TTL.
        out_dir1 = os.path.join(self.td.name, "out1")
        buf1 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "scan", side_effect=fake_scan), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf1), contextlib.redirect_stderr(io.StringIO()):
            rc1 = gate.main(["--strict", "--project", "webviews", "--project", "web", "--out-dir", out_dir1])
        self.assertEqual(rc1, 0, buf1.getvalue())
        self.assertEqual(sorted(p for p, _ in scanned), ["web", "webviews"])
        self.assertEqual(len(srv.has_calls), 1)
        self.assertEqual(len(srv.has_calls[0]), 2)
        self.assertTrue(all(k.startswith("ci-react-doctor/") for k in srv.has_calls[0]))
        self.assertEqual(len(srv.put_headers), 2)
        self.assertTrue(all(ttl == "604800" for _, ttl in srv.put_headers))
        self.assertNotIn("cached (prismd)", buf1.getvalue())

        # 2. Warm run: skips BOTH run_install AND scan; still writes JSON reports to --out-dir!
        # Even remove node_modules to prove install is not invoked on 100% cache hit.
        import shutil as _shutil
        _shutil.rmtree(os.path.join(tool_dir, "node_modules"))
        out_dir2 = os.path.join(self.td.name, "out2")
        buf2 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_install", side_effect=AssertionError("must not install")), \
                mock.patch.object(gate, "scan", side_effect=AssertionError("must not scan")), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf2), contextlib.redirect_stderr(io.StringIO()):
            rc2 = gate.main(["--strict", "--project", "webviews", "--project", "web", "--out-dir", out_dir2])
        self.assertEqual(rc2, 0, buf2.getvalue())
        self.assertIn("react-doctor: 2/2 project(s) cached (prismd)", buf2.getvalue())
        self.assertTrue(os.path.isfile(os.path.join(out_dir2, "webviews.json")))
        self.assertTrue(os.path.isfile(os.path.join(out_dir2, "web.json")))

        # 3. Baseline tightening still re-evaluates fresh on cached raw report without re-scanning!
        with open(self.baseline, "w", encoding="utf-8") as handle:
            json.dump({"projects": {}}, handle)
        out_dir3 = os.path.join(self.td.name, "out3")
        buf3 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_install", side_effect=AssertionError("must not install")), \
                mock.patch.object(gate, "scan", side_effect=AssertionError("must not scan")), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf3), contextlib.redirect_stderr(io.StringIO()):
            rc3 = gate.main(["--strict", "--project", "webviews", "--out-dir", out_dir3])
        self.assertEqual(rc3, 1, buf3.getvalue())
        self.assertIn("react-doctor: 1/1 project(s) cached (prismd)", buf3.getvalue())

        # 4. Cross-commit edit to web/src/b.tsx: webviews STAYS cached, only web re-scans!
        self._make_fake_binary_and_node_modules(repo_dir, tool_dir, ["webviews", "web"])
        with open(self.baseline, "w", encoding="utf-8") as handle:
            json.dump({"projects": {"webviews": {"src/a.tsx::react-doctor/r1": 1}}}, handle)
        with open(os.path.join(repo_dir, "web", "src", "b.tsx"), "w", encoding="utf-8") as handle:
            handle.write("export const B = () => 123;\n")
        _git_commit_all(repo_dir, "edit web only")
        scanned.clear()
        out_dir4 = os.path.join(self.td.name, "out4")
        buf4 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "scan", side_effect=fake_scan), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf4), contextlib.redirect_stderr(io.StringIO()):
            rc4 = gate.main(["--strict", "--project", "webviews", "--project", "web", "--out-dir", out_dir4])
        self.assertEqual(rc4, 0, buf4.getvalue())
        self.assertEqual(scanned, [("web", None)])
        self.assertIn("react-doctor: 1/2 project(s) cached (prismd)", buf4.getvalue())

    def test_scoped_changed_from_cache_hit_and_config_invalidation(self):
        repo_dir, tool_dir = self._make_repo({
            "webviews/package.json": json.dumps({"dependencies": {"react": "19.0.0"}}),
            "webviews/src/a.tsx": "export const A = () => 1;\n",
            "webviews/src/other.tsx": "export const O = () => 1;\n",
        })
        with open(os.path.join(repo_dir, "webviews", "src", "a.tsx"), "w", encoding="utf-8") as handle:
            handle.write("export const A = () => 2;\n")
        _git_commit_all(repo_dir, "edit a.tsx")
        self._make_fake_binary_and_node_modules(repo_dir, tool_dir, ["webviews"])
        srv = self._start_prismd()
        env = {
            "PRISM_DAEMON_SOCKET": srv.sock_path,
            "CMUX_PRISMD_DISABLE": "",
            "CMUX_PRISM_DAEMON": "",
            "CMUX_REACT_DOCTOR_NO_PRISM_CACHE": "",
            "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
        }
        scanned = []

        def fake_scan(binary, project, out_dir, files=None):
            scanned.append((project, files))
            out_path = os.path.join(out_dir, gate.report_name(project) + ".json")
            with open(out_path, "w", encoding="utf-8") as handle:
                json.dump(report(), handle)
            return out_path

        # 1. Cold scoped run populates cache under mode="scoped".
        buf1 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "scan", side_effect=fake_scan), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf1), contextlib.redirect_stderr(io.StringIO()):
            rc1 = gate.main(["--strict", "--changed-from", "HEAD~1", "--out-dir", os.path.join(self.td.name, "s1")])
        self.assertEqual(rc1, 0, buf1.getvalue())
        self.assertEqual(scanned, [("webviews", ["src/a.tsx"])])
        self.assertEqual(len(srv.store), 1)

        # 2. Warm scoped run hits cache without calling run_install or scan.
        buf2 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_install", side_effect=AssertionError("must not install")), \
                mock.patch.object(gate, "scan", side_effect=AssertionError("must not scan")), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf2), contextlib.redirect_stderr(io.StringIO()):
            rc2 = gate.main(["--strict", "--changed-from", "HEAD~1", "--out-dir", os.path.join(self.td.name, "s2")])
        self.assertEqual(rc2, 0, buf2.getvalue())
        self.assertIn("react-doctor: 1/1 project(s) cached (prismd)", buf2.getvalue())

        # 3. Changing webviews/package.json invalidates the scoped key.
        old_keys = gate._prism_build_project_keys(repo_dir, ["webviews"], {"webviews": {"lint_files": ["src/a.tsx"], "scoped_files": {"src/a.tsx"}}})
        with open(os.path.join(repo_dir, "webviews", "package.json"), "w", encoding="utf-8") as handle:
            json.dump({"dependencies": {"react": "19.1.0"}}, handle)
        _git_commit_all(repo_dir, "bump react")
        new_keys = gate._prism_build_project_keys(repo_dir, ["webviews"], {"webviews": {"lint_files": ["src/a.tsx"], "scoped_files": {"src/a.tsx"}}})
        self.assertNotEqual(old_keys["webviews"][0], new_keys["webviews"][0])

    def test_opt_outs_dirty_tree_and_failed_scan_fail_closed(self):
        repo_dir, tool_dir = self._make_repo({
            "webviews/package.json": json.dumps({"dependencies": {"react": "19.0.0"}}),
            "webviews/src/a.tsx": "export const A = () => 1;\n",
            "web/package.json": json.dumps({"dependencies": {"react": "19.0.0"}}),
            "web/src/b.tsx": "export const B = () => 1;\n",
        })
        self._make_fake_binary_and_node_modules(repo_dir, tool_dir, ["webviews", "web"])
        srv = self._start_prismd()
        base_env = {
            "PRISM_DAEMON_SOCKET": srv.sock_path,
            "CMUX_PRISMD_DISABLE": "",
            "CMUX_PRISM_DAEMON": "",
            "CMUX_REACT_DOCTOR_NO_PRISM_CACHE": "",
            "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
        }
        scanned = []

        def fake_scan_mixed(binary, project, out_dir, files=None):
            scanned.append(project)
            out_path = os.path.join(out_dir, gate.report_name(project) + ".json")
            data = report() if project == "webviews" else {"ok": False, "reactDetected": False, "error": "boom", "diagnostics": []}
            with open(out_path, "w", encoding="utf-8") as handle:
                json.dump(data, handle)
            return out_path

        # Failed scan (web) is never cached while passing sibling (webviews) IS cached.
        buf_mix = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "scan", side_effect=fake_scan_mixed), \
                mock.patch.dict(os.environ, base_env), \
                contextlib.redirect_stdout(buf_mix), contextlib.redirect_stderr(io.StringIO()):
            rc_mix = gate.main(["--strict", "--project", "webviews", "--project", "web", "--out-dir", os.path.join(self.td.name, "m1")])
        self.assertEqual(rc_mix, 1)
        self.assertEqual(len(srv.store), 1)

        # Opt-out flags & env vars (including Rule #0 PRISM_DAEMON_SOCKET="") bypass prismd.
        opt_outs = [
            ({}, ["--no-prism-cache"]),
            ({"CMUX_PRISMD_DISABLE": "1"}, []),
            ({"PRISM_DAEMON_SOCKET": ""}, []),
            ({"CMUX_REACT_DOCTOR_NO_PRISM_CACHE": "1"}, []),
            ({"CMUX_NEW_RED_ONLY_RECHECK_PATHS": "webviews/src/a.tsx"}, []),
        ]
        for extra_env, extra_args in opt_outs:
            scanned.clear()
            has_before = len(srv.has_calls)
            buf = io.StringIO()
            with mock.patch.object(gate, "REPO", repo_dir), \
                    mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                    mock.patch.object(gate, "scan", side_effect=fake_scan_mixed), \
                    mock.patch.dict(os.environ, {**base_env, **extra_env}), \
                    contextlib.redirect_stdout(buf), contextlib.redirect_stderr(io.StringIO()):
                rc = gate.main(["--strict", "--project", "webviews", "--out-dir", os.path.join(self.td.name, "opt"), *extra_args])
            self.assertEqual(rc, 0)
            self.assertEqual(scanned, ["webviews"])
            self.assertEqual(len(srv.has_calls), has_before)
            self.assertNotIn("cached (prismd)", buf.getvalue())

        # Dirty working tree fails closed.
        with open(os.path.join(repo_dir, "webviews", "src", "a.tsx"), "w", encoding="utf-8") as handle:
            handle.write("export const A = () => 999;\n")
        scanned.clear()
        has_before = len(srv.has_calls)
        buf_d = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "scan", side_effect=fake_scan_mixed), \
                mock.patch.dict(os.environ, base_env), \
                contextlib.redirect_stdout(buf_d), contextlib.redirect_stderr(io.StringIO()):
            rc_d = gate.main(["--strict", "--project", "webviews", "--out-dir", os.path.join(self.td.name, "dirty")])
        self.assertEqual(rc_d, 0)
        self.assertEqual(scanned, ["webviews"])
        self.assertEqual(len(srv.has_calls), has_before)
        self.assertNotIn("cached (prismd)", buf_d.getvalue())

    def test_ci_stable_overlay_under_scripts_ci_and_tests_preserves_prismd_hits(self):
        repo_dir, tool_dir = self._make_repo({
            "webviews/package.json": json.dumps({"dependencies": {"react": "19.0.0"}}),
            "webviews/src/a.tsx": "export const A = () => 1;\n",
            "scripts/ci/other.py": "# v1\n",
            "tests/test_other.py": "# v1\n",
        })
        self._make_fake_binary_and_node_modules(repo_dir, tool_dir, ["webviews"])
        srv = self._start_prismd()
        base_env = {
            "PRISM_DAEMON_SOCKET": srv.sock_path,
            "CMUX_PRISMD_DISABLE": "",
            "CMUX_PRISM_DAEMON": "",
            "CMUX_REACT_DOCTOR_NO_PRISM_CACHE": "",
            "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
        }
        scanned = []

        def fake_scan(_binary, project, out_dir, files=None):
            scanned.append(project)
            out_path = os.path.join(out_dir, gate.report_name(project) + ".json")
            with open(out_path, "w", encoding="utf-8") as handle:
                json.dump(report(), handle)
            return out_path

        # Overlay dirty/untracked files under scripts/ci/ and tests/ (as ci-stable does).
        with open(os.path.join(repo_dir, "scripts", "ci", "other.py"), "w", encoding="utf-8") as handle:
            handle.write("# overlaid\n")
        with open(os.path.join(repo_dir, "tests", "test_new_overlay.py"), "w", encoding="utf-8") as handle:
            handle.write("# overlaid\n")

        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "scan", side_effect=fake_scan), \
                mock.patch.dict(os.environ, base_env), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            rc1 = gate.main(["--strict", "--project", "webviews", "--out-dir", os.path.join(self.td.name, "ov1")])
        self.assertEqual(rc1, 0)
        self.assertEqual(scanned, ["webviews"])

        scanned.clear()
        buf2 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "scan", side_effect=fake_scan), \
                mock.patch.dict(os.environ, base_env), \
                contextlib.redirect_stdout(buf2), contextlib.redirect_stderr(io.StringIO()):
            rc2 = gate.main(["--strict", "--project", "webviews", "--out-dir", os.path.join(self.td.name, "ov2")])
        self.assertEqual(rc2, 0)
        self.assertEqual(scanned, [])
        self.assertIn("react-doctor: 1/1 project(s) cached (prismd)", buf2.getvalue())

    def test_l2_disk_cache_fallback_large_reports_and_l1_backfill(self):
        repo_dir, tool_dir = self._make_repo({
            "webviews/package.json": json.dumps({"dependencies": {"react": "19.0.0"}}),
            "webviews/src/a.tsx": "export const A = () => 1;\n",
            "web/package.json": json.dumps({"dependencies": {"react": "19.0.0"}}),
            "web/src/b.tsx": "export const B = () => 2;\n",
        })
        self._make_fake_binary_and_node_modules(repo_dir, tool_dir, ["webviews", "web"])
        disk_root = os.path.join(self.td.name, "shared-cache")
        os.makedirs(disk_root, exist_ok=True)
        scanned = []

        # Create a large high-entropy report for webviews that exceeds L1 prismd's 60 KiB cap,
        # plus a normal report for web that fits in L1 prismd.
        large_diags = [
            {
                "id": f"src/f{i:04d}.tsx::react-doctor/r{i}",
                "filePath": f"src/f{i:04d}.tsx",
                "plugin": "react-doctor",
                "rule": f"r{i}",
                "severity": "warning",
                "line": i + 1,
                "column": 1,
                "message": f"msg-{i}-" + hashlib.sha256(f"m{i}".encode()).hexdigest(),
                "help": f"help-{i}-" + hashlib.sha256(f"h{i}".encode()).hexdigest(),
            }
            for i in range(900)
        ]

        def fake_scan(_binary, project, out_dir, files=None):
            scanned.append(project)
            out_path = os.path.join(out_dir, gate.report_name(project) + ".json")
            data = {"ok": True, "reactDetected": True, "diagnostics": large_diags} if project == "webviews" else report()
            with open(out_path, "w", encoding="utf-8") as handle:
                json.dump(data, handle, indent=2)
            return out_path

        # 1. Cold run without prismd (PRISM_DAEMON_SOCKET=""): populates L2 disk cache for both projects.
        env_no_prism = {
            "PRISM_DAEMON_SOCKET": "",
            "CMUX_CI_SHARED_CACHE_DIR": disk_root,
            "CMUX_CI_CACHE_DIR": "",
            "CMUX_REACT_DOCTOR_NO_DISK_CACHE": "",
            "CMUX_REACT_DOCTOR_NO_PRISM_CACHE": "",
            "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
        }
        buf1 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "scan", side_effect=fake_scan), \
                mock.patch.dict(os.environ, env_no_prism), \
                contextlib.redirect_stdout(buf1), contextlib.redirect_stderr(io.StringIO()):
            rc1 = gate.main(["--strict", "--project", "webviews", "--project", "web", "--out-dir", os.path.join(self.td.name, "d1")])
        self.assertEqual(rc1, 0, buf1.getvalue())
        self.assertEqual(sorted(scanned), ["web", "webviews"])
        cache_files = [f for f in os.listdir(os.path.join(disk_root, "react-doctor-cache")) if f.endswith(".json")]
        self.assertEqual(len(cache_files), 2)

        # 2. Warm run without prismd: BOTH large webviews report AND web hit L2 disk cache without install/scan!
        scanned.clear()
        buf2 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_install", side_effect=AssertionError("must not install")), \
                mock.patch.object(gate, "scan", side_effect=AssertionError("must not scan")), \
                mock.patch.dict(os.environ, env_no_prism), \
                contextlib.redirect_stdout(buf2), contextlib.redirect_stderr(io.StringIO()):
            rc2 = gate.main(["--strict", "--project", "webviews", "--project", "web", "--out-dir", os.path.join(self.td.name, "d2")])
        self.assertEqual(rc2, 0, buf2.getvalue())
        self.assertIn("react-doctor: 2/2 project(s) cached (disk)", buf2.getvalue())

        # 3. With a fresh L1 prismd, web hits L2 disk AND backfills L1 prismd; oversized webviews stays on L2 disk.
        srv = self._start_prismd()
        env_both = {**env_no_prism, "PRISM_DAEMON_SOCKET": srv.sock_path}
        buf3 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_install", side_effect=AssertionError("must not install")), \
                mock.patch.object(gate, "scan", side_effect=AssertionError("must not scan")), \
                mock.patch.dict(os.environ, env_both), \
                contextlib.redirect_stdout(buf3), contextlib.redirect_stderr(io.StringIO()):
            rc3 = gate.main(["--strict", "--project", "webviews", "--project", "web", "--out-dir", os.path.join(self.td.name, "d3")])
        self.assertEqual(rc3, 0, buf3.getvalue())
        self.assertIn("react-doctor: 2/2 project(s) cached (disk)", buf3.getvalue())
        # web was backfilled into L1 prismd (webviews exceeded 60 KiB L1 cap).
        self.assertEqual(len(srv.store), 1)

        # 4. Next run with both L1 + L2 hits web from L1 prismd and webviews from L2 disk!
        buf4 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "run_install", side_effect=AssertionError("must not install")), \
                mock.patch.object(gate, "scan", side_effect=AssertionError("must not scan")), \
                mock.patch.dict(os.environ, env_both), \
                contextlib.redirect_stdout(buf4), contextlib.redirect_stderr(io.StringIO()):
            rc4 = gate.main(["--strict", "--project", "webviews", "--project", "web", "--out-dir", os.path.join(self.td.name, "d4")])
        self.assertEqual(rc4, 0, buf4.getvalue())
        self.assertIn("react-doctor: 2/2 project(s) cached (prismd, disk)", buf4.getvalue())

        # 5. CMUX_REACT_DOCTOR_NO_DISK_CACHE=1 disables L2 disk lookup and forces scan when prismd is off.
        buf5 = io.StringIO()
        with mock.patch.object(gate, "REPO", repo_dir), \
                mock.patch.object(gate, "TOOL_DIR", tool_dir), \
                mock.patch.object(gate, "scan", side_effect=fake_scan), \
                mock.patch.dict(os.environ, {**env_no_prism, "CMUX_REACT_DOCTOR_NO_DISK_CACHE": "1"}), \
                contextlib.redirect_stdout(buf5), contextlib.redirect_stderr(io.StringIO()):
            rc5 = gate.main(["--strict", "--project", "web", "--out-dir", os.path.join(self.td.name, "d5")])
        self.assertEqual(rc5, 0, buf5.getvalue())
        self.assertEqual(scanned, ["web"])
        self.assertNotIn("cached", buf5.getvalue())


if __name__ == "__main__":
    unittest.main()
