"""Webviews checks compare a failing check's output with the base's; a temp path's random part never makes a finding new.

`fast_gate_webviews_checks.key` already drops a `mktemp -d` dir's `.XXXXXX` suffix (cmux#54186, run 46043766720).
Three other temp names reach the same comparison with a random part it kept:
- Python's tempfile names (`/tmp/tmpk3j_x9ab`), which a check's helper prints when it
  fails inside one;
- a GitHub-hosted runner's `$RUNNER_TEMP/<uuid>` dirs (`/home/runner/work/_temp/eb5d63b3-9d0e-...`);
- an Oxlint diagnostic or a workflow-command finding whose path lies under a temp dir: those are keyed by their own
  parser, which unrooted them but never dropped the temp suffix, so a base diagnostic in a mktemp dir read as new.
Each case: two runs that differ only by the temp name compare equal; a different finding still counts as new.
Run: python3 cmux/tests/test_fast_gate_webviews_temp_keys.py -v
"""
from __future__ import annotations

import sys
import unittest
import unittest.mock
import tempfile
import subprocess
import shutil
import contextlib
import io
import json
import multiprocessing.util
import os
import socket
import threading
import time
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_webviews_checks as checks  # noqa: E402

_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False
_WV_EMPTY_GIT_TPL: Path | None = None
_WV_EMPTY_GIT_TPL_PID: int | None = None


def _ensure_empty_git_tpl() -> Path:
    global _WV_EMPTY_GIT_TPL, _WV_EMPTY_GIT_TPL_PID
    if _WV_EMPTY_GIT_TPL is not None and _WV_EMPTY_GIT_TPL.exists():
        return _WV_EMPTY_GIT_TPL
    tpl = Path(tempfile.mkdtemp(prefix="wv-git-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True),
        exitpriority=0,
    )
    env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", "--template=", str(tpl)], check=True, env=env, timeout=10)
    _WV_EMPTY_GIT_TPL = tpl
    _WV_EMPTY_GIT_TPL_PID = owner_pid
    return tpl


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True
    _ensure_empty_git_tpl()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()


class TempKeys(unittest.TestCase):
    def test_python_tempfile_names_key_alike(self):
        def red(name: str) -> str:
            return f"Error: ENOENT: no such file or directory, open '/tmp/{name}/out.json'\n"
        self.assertEqual(checks.added(red("tmpk3j_x9ab"), red("tmpq81zzr0c")), [])
        mac = "/private/var/folders/xy/abc123/T"
        self.assertEqual(checks.added(f"open {mac}/tmpk3j_x9ab/a\n", f"open {mac}/tmp0a9b8c7d/a\n"), [])

    def test_runner_temp_uuid_dirs_key_alike(self):
        def red(uuid: str) -> str:
            return f"failed to read /home/runner/work/_temp/{uuid}/report.json\n"
        self.assertEqual(checks.added(red("eb5d63b3-9d0e-4488-8fff-e5c3d64f3eb8"),
                                      red("70924a2b-998f-4bba-b202-a5b9bfba79d2")), [])

    def test_a_diagnostic_under_a_temp_dir_keys_alike(self):
        def diag(suffix: str) -> str:
            return ("  x typescript(TS2307): Cannot find module 'happy-dom'.\n"
                    f"   ,-[/tmp/web-check.{suffix}/src/a.ts:3:1]\n"
                    "  3 | import 'happy-dom'\n"
                    "    `----\n")
        self.assertEqual(checks.added(diag("QNX9SC"), diag("a1B2c3")), [])

    def test_a_different_finding_is_still_new(self):
        base = "failed to read /home/runner/work/_temp/eb5d63b3-9d0e-4488-8fff-e5c3d64f3eb8/report.json\n"
        merge = base.replace("eb5d63b3", "11111111") + "Error: open '/tmp/tmpk3j_x9ab/other.json'\n"
        self.assertEqual(checks.added(merge, base), ["Error: open '/tmp/tmpk3j_x9ab/other.json'"])
        # A real directory that only looks like a temp root keeps its whole name.
        self.assertEqual(checks.added("read /srv/tmpk3j_x9ab/a\n", "read /srv/tmpq81zzr0c/a\n"),
                         ["read /srv/tmpk3j_x9ab/a"])

    def test_findings_that_only_moved_are_the_bases(self):
        # cmux#89103: 32 lines deleted above the base's own two findings.
        def red(count: int, lines: str) -> str:
            return f"conversation.css: {count} raw z-index, baseline 0 (lines {lines})\n"
        self.assertEqual(checks.added(red(2, "2748, 9015"), red(2, "2780, 9047")), [])
        # One more in the same file changes the count, so it is still this change's.
        self.assertEqual(checks.added(red(3, "2748, 3000, 9015"), red(2, "2780, 9047")),
                         ["conversation.css: 3 raw z-index, baseline 0 (lines 2748, 3000, 9015)"])



class ParallelBaseReruns(unittest.TestCase):
    """Failing checks run their base comparisons in parallel and produce byte-identical output and
    verdicts to serial execution (WEBVIEWS_CHECKS_JOBS=1)."""

    def test_parallel_base_reruns_overlap_and_match_serial_output(self):
        selected = [
            "check:effect-cleanup",
            "check:browser-lanes",
            "check:fixed-waits",
            "check:design-tokens",
        ]
        merge_outputs = {
            "check:effect-cleanup": (1, "src/a.ts:10: base lint error\n"),
            "check:browser-lanes": (1, "src/b.ts:20: base lane error\nsrc/b.ts:25: pr new error\n"),
            "check:fixed-waits": (0, ""),
            "check:design-tokens": (1, "src/c.ts:5: base token error\n"),
        }
        base_outputs = {
            "check:effect-cleanup": (1, "src/a.ts:10: base lint error\n"),
            "check:browser-lanes": (1, "src/b.ts:20: base lane error\n"),
            "check:design-tokens": (1, "src/c.ts:5: base token error\n"),
        }

        def run_with(jobs: str, delay_s: float):
            active = 0
            max_base_active = 0
            lock = threading.Lock()
            base_root = Path("/tmp/fake-base-tree/webviews")

            class FakeBase:
                def __init__(self, repo, base):
                    self.calls = 0

                def webviews(self):
                    self.calls += 1
                    return base_root

                def close(self):
                    pass

            def fake_run(webviews_dir: Path, check: str, fixit: bool = False):
                nonlocal active, max_base_active
                if webviews_dir == base_root:
                    with lock:
                        active += 1
                        max_base_active = max(max_base_active, active)
                    time.sleep(delay_s)
                    with lock:
                        active -= 1
                    return base_outputs[check]
                return merge_outputs[check]

            buf = io.StringIO()
            t0 = time.monotonic()
            with mock.patch.dict(os.environ, {"WEBVIEWS_CHECKS_JOBS": jobs}), \
                 mock.patch.object(checks, "BaseTree", FakeBase), \
                 mock.patch.object(checks, "run_check", side_effect=fake_run), \
                 mock.patch.object(checks, "crash_retried", side_effect=lambda w, c, rc, out, f=False: (rc, out, False)), \
                 mock.patch.object(Path, "is_file", return_value=True), \
                 contextlib.redirect_stdout(buf):
                rc = checks.main(["--base", "deadbeefcafe0123456789", "--no-install",
                                  *[arg for c in selected for arg in ("--only", c)]])
            return rc, buf.getvalue(), time.monotonic() - t0, max_base_active

        rc_serial, out_serial, dt_serial, conc_serial = run_with("1", 0.12)
        rc_parallel, out_parallel, dt_parallel, conc_parallel = run_with("4", 0.12)

        self.assertEqual(rc_serial, 1)
        self.assertEqual(rc_parallel, rc_serial)
        self.assertEqual(out_parallel, out_serial, "parallel base reruns must preserve exact stdout and verdict order")
        self.assertEqual(conc_serial, 1)
        self.assertGreaterEqual(conc_parallel, 2, "failing base checks must execute concurrently")
        self.assertLess(dt_parallel, dt_serial * 0.7,
                        f"expected parallel ({dt_parallel:.3f}s) faster than serial ({dt_serial:.3f}s)")

class WebviewsBunInstallLockAndNativeBindingTests(unittest.TestCase):
    """PR #87464 (job 156474101875, runner w44): webviews-checks ran bun install without $CI_TOOLS/bun-install.lock
    while webviews-typecheck installed into the same webviews/node_modules, leaving vite/rolldown missing its native
    binding. bun_install() must hold the shared lock, skip redundant installs when stamped + healthy, and auto-repair
    missing/corrupted native bindings."""

    def test_uses_ci_tools_bun_install_lock_and_falls_back_to_cwd(self):
        with tempfile.TemporaryDirectory() as tmp:
            cwd = Path(tmp) / "webviews"
            tools = Path(tmp) / "tools"
            cwd.mkdir()
            with unittest.mock.patch.dict(os.environ, {"CI_TOOLS": str(tools)}):
                self.assertEqual(checks.bun_install_lock_path(cwd), tools / "bun-install.lock")
                with checks.bun_install_lock(cwd) as locked:
                    self.assertEqual(locked, tools / "bun-install.lock")
                    self.assertTrue(locked.is_file())
            with unittest.mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop("CI_TOOLS", None)
                self.assertEqual(checks.bun_install_lock_path(cwd), cwd / ".bun-install.lock")

    def test_stamp_hit_with_healthy_bindings_skips_redundant_bun_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            cwd = Path(tmp) / "webviews"
            (cwd / "node_modules").mkdir(parents=True)
            (cwd / "package.json").write_text('{"dependencies":{"vite":"npm:@voidzero-dev/vite-plus-core@1.3.0"}}')
            (cwd / "bun.lock").write_text("{}")
            calls = []

            def fake_run(cmd, **kwargs):
                calls.append(cmd)
                (cwd / "node_modules").mkdir(exist_ok=True)
                return subprocess.CompletedProcess(cmd, 0)

            with unittest.mock.patch.dict(os.environ, {"CI_TOOLS": tmp}), \
                    unittest.mock.patch.object(checks, "_bun_version", return_value="1.4.4"), \
                    unittest.mock.patch.object(checks, "verify_native_bindings", return_value=(True, "")), \
                    unittest.mock.patch.object(checks.subprocess, "run", side_effect=fake_run):
                self.assertEqual(checks.bun_install(cwd), 0)
                self.assertEqual(len(calls), 1)
                self.assertEqual(calls[0], ["bun", "install", "--frozen-lockfile"])
                self.assertEqual(checks.bun_install(cwd), 0)
                self.assertEqual(len(calls), 1)

    def test_corrupted_native_binding_triggers_clean_reinstall_auto_repair(self):
        with tempfile.TemporaryDirectory() as tmp:
            cwd = Path(tmp) / "webviews"
            stale = cwd / "node_modules" / "stale-marker"
            stale.parent.mkdir(parents=True)
            stale.write_text("corrupt")
            (cwd / "package.json").write_text('{"devDependencies":{"vite-plus":"1.3.0"}}')
            calls = []
            removed_before_force = []

            def fake_run(cmd, **kwargs):
                calls.append(cmd)
                if "--force" in cmd:
                    removed_before_force.append(not stale.exists())
                (cwd / "node_modules").mkdir(exist_ok=True)
                return subprocess.CompletedProcess(cmd, 0)

            probe_results = iter([
                (False, "Cannot find native binding. npm has a bug related to optional dependencies"),
                (True, ""),
            ])
            with unittest.mock.patch.dict(os.environ, {"CI_TOOLS": tmp}), \
                    unittest.mock.patch.object(checks, "_bun_version", return_value="1.4.4"), \
                    unittest.mock.patch.object(checks, "verify_native_bindings", side_effect=lambda _: next(probe_results)), \
                    unittest.mock.patch.object(checks.subprocess, "run", side_effect=fake_run):
                self.assertEqual(checks.bun_install(cwd), 0)
            self.assertEqual(calls, [
                ["bun", "install", "--frozen-lockfile"],
                ["bun", "install", "--frozen-lockfile", "--force"],
            ])
            self.assertEqual(removed_before_force, [True])
            self.assertTrue((cwd / "node_modules" / checks.BUN_INSTALL_STAMP).is_file())

    def test_persistent_missing_native_binding_fails_without_writing_stamp(self):
        with tempfile.TemporaryDirectory() as tmp:
            cwd = Path(tmp) / "webviews"
            cwd.mkdir()
            (cwd / "package.json").write_text('{"devDependencies":{"vite-plus":"1.3.0"}}')

            def fake_run(cmd, **kwargs):
                (cwd / "node_modules").mkdir(exist_ok=True)
                return subprocess.CompletedProcess(cmd, 0)

            with unittest.mock.patch.dict(os.environ, {"CI_TOOLS": tmp}), \
                    unittest.mock.patch.object(checks, "_bun_version", return_value="1.4.4"), \
                    unittest.mock.patch.object(checks, "verify_native_bindings", return_value=(False, "Cannot find native binding")), \
                    unittest.mock.patch.object(checks.subprocess, "run", side_effect=fake_run):
                self.assertEqual(checks.bun_install(cwd), 1)
            self.assertFalse((cwd / "node_modules" / checks.BUN_INSTALL_STAMP).exists())

    def test_verify_native_bindings_detects_broken_and_healthy_module_with_real_runtime(self):
        if not (shutil.which("node") or shutil.which("bun")):
            self.skipTest("no node or bun on PATH")
        with tempfile.TemporaryDirectory() as tmp:
            cwd = Path(tmp) / "webviews"
            pkg_dir = cwd / "node_modules" / "oxc-transform-react"
            pkg_dir.mkdir(parents=True)
            (cwd / "package.json").write_text('{"devDependencies":{"oxc-transform-react":"0.145.0"}}')
            (pkg_dir / "package.json").write_text('{"name":"oxc-transform-react","main":"index.js"}')
            (pkg_dir / "index.js").write_text(
                'throw new Error("Cannot find native binding. npm has a bug related to optional dependencies");\n'
            )
            ok, detail = checks.verify_native_bindings(cwd)
            self.assertFalse(ok)
            self.assertIn("Cannot find native binding", detail)

            (pkg_dir / "index.js").write_text("module.exports = { transform: () => ({}) };\n")
            ok, detail = checks.verify_native_bindings(cwd)
            self.assertTrue(ok, detail)

    def test_install_only_flag_runs_locked_install_and_exits(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "webviews").mkdir()
            with unittest.mock.patch.object(checks, "bun_install", return_value=0) as inst, \
                    unittest.mock.patch.object(checks, "run_check", side_effect=AssertionError("should not run checks")):
                self.assertEqual(checks.main(["--repo", str(repo), "--install-only"]), 0)
            inst.assert_called_once_with((repo / "webviews").resolve())




class ExcusedMarkerTest(unittest.TestCase):
    """CI_NEW_RED_ONLY_EXCUSED_FILE stays empty on clean head passes and records a reason whenever a
    failing head check is excused via base comparison or optional-only filtering."""

    def _run_main(self, head_result, base_result=None, extra_args=()):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            (repo / "webviews").mkdir(parents=True)
            base_wv = Path(tmp) / "base" / "webviews"
            base_wv.mkdir(parents=True)
            excused_file = Path(tmp) / "excused.txt"
            excused_file.write_text("", encoding="utf-8")

            class FakeBase:
                def __init__(self, *_a):
                    pass

                def webviews(self):
                    return base_wv

                def close(self):
                    pass

            def fake_run_check(wv, check, fixit=False):
                if wv == base_wv:
                    return base_result
                return head_result

            @checks.contextlib.contextmanager
            def noop_scope(*_a, **_kw):
                yield

            argv = ["--repo", str(repo), "--no-install", "--base", "a" * 40, "--only", "typecheck", *extra_args]
            with unittest.mock.patch.dict(os.environ, {checks.EXCUSED_FILE_ENV: str(excused_file), "WEBVIEWS_CHECKS_JOBS": "1"}), \
                    unittest.mock.patch.object(checks, "BaseTree", FakeBase), \
                    unittest.mock.patch.object(checks, "changed_files_scope", noop_scope), \
                    unittest.mock.patch.object(checks, "full_scan_scope", noop_scope), \
                    unittest.mock.patch.object(checks, "crash_retried", side_effect=lambda _wv, _c, code, out, *_a: (code, out, False)), \
                    unittest.mock.patch.object(checks, "run_check", side_effect=fake_run_check):
                rc = checks.main(argv)
            return rc, excused_file.read_text(encoding="utf-8")

    def test_clean_head_pass_leaves_excused_file_empty(self):
        rc, marker = self._run_main(head_result=(0, "ok\n"))
        self.assertEqual(rc, 0)
        self.assertEqual(marker, "")

    def test_base_excused_failure_writes_excused_marker(self):
        err = "src/App.tsx(12,5): error TS2322: Type 'number' is not assignable to type 'string'.\n"
        rc, marker = self._run_main(head_result=(1, err), base_result=(1, err))
        self.assertEqual(rc, 0)
        self.assertIn("typecheck:base-excused", marker)

    def test_optional_only_excused_typecheck_writes_excused_marker(self):
        err = "src/optional.tsx(1,1): error TS2307: Cannot find module.\n"
        with unittest.mock.patch.object(checks, "optional_only", return_value=["optional-unit"]):
            rc, marker = self._run_main(head_result=(1, err), base_result=(0, ""))
        self.assertEqual(rc, 0)
        self.assertIn("typecheck:optional-only", marker)




class EarlyBaseOverlapTests(unittest.TestCase):
    """When a fast check fails while a slow merge check (like check:bundle-matrix) is still running,
    BaseTree.webviews() and the base rerun overlap with the slow check while preserving exact stdout and
    stripping CMUX_WEB_LINT_CHANGED_FILES on base subprocesses."""

    def test_fast_failure_overlaps_base_setup_and_rerun_with_slow_merge_check(self):
        selected = ["check:catalog-unused", "check:bundle-matrix"]
        base_root = Path("/tmp/fake-overlap-base/webviews")
        events: list[str] = []
        base_prep_started = threading.Event()
        base_rerun_started = threading.Event()
        overlapped: list[bool] = []

        class FakeBase:
            def __init__(self, repo, base):
                pass

            def webviews(self):
                events.append("base_prep_start")
                base_prep_started.set()
                events.append("base_prep_end")
                return base_root

            def close(self):
                pass

        def fake_run(webviews_dir: Path, check: str, fixit: bool = False):
            if webviews_dir == base_root:
                self.assertIn(
                    checks.CHANGED_FILES_ENV,
                    getattr(checks._SUBPROCESS_ENV_DROP, "keys", ()),
                    "base reruns overlapping merge checks must drop CHANGED_FILES_ENV per thread",
                )
                events.append(f"base_{check}_start")
                base_rerun_started.set()
                events.append(f"base_{check}_end")
                return (1, "webviews/a.xcstrings: unused key foo\n")
            if check == "check:bundle-matrix":
                # Deterministic barrier: block until base setup AND base rerun start concurrently.
                overlapped.append(base_rerun_started.wait(timeout=10.0))
                events.append("merge_bundle_end")
                return (0, "web bundle matrix: green\n")
            return (1, "webviews/a.xcstrings: unused key foo\n")

        buf = io.StringIO()
        with mock.patch.dict(os.environ, {"WEBVIEWS_CHECKS_JOBS": "4"}), \
                mock.patch.object(checks, "BaseTree", FakeBase), \
                mock.patch.object(checks, "run_check", side_effect=fake_run), \
                mock.patch.object(checks, "crash_retried", side_effect=lambda w, c, rc, out, f=False: (rc, out, False)), \
                mock.patch.object(Path, "is_file", return_value=True), \
                contextlib.redirect_stdout(buf):
            rc = checks.main(["--base", "deadbeefcafe0123456789", "--no-install",
                              *[arg for c in selected for arg in ("--only", c)]])
        self.assertEqual(rc, 0, buf.getvalue())
        self.assertIn("webviews checks: check:catalog-unused fails on the base", buf.getvalue())
        self.assertIn("web bundle matrix: green", buf.getvalue())
        self.assertTrue(base_prep_started.is_set(), f"base prep never started: {events}")
        self.assertEqual(overlapped, [True], f"base setup/rerun must overlap with slow merge check: {events}")



class _FakePrismdWebviewsServer:
    def __init__(self, sock_path: str) -> None:
        self._sock_path = sock_path
        self._stop = threading.Event()
        self.ac_store: dict[str, bytes] = {}
        self.put_headers: list[dict[str, str]] = []
        self.requests: list[tuple[str, str]] = []
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(sock_path)
        self._sock.listen(16)
        self._sock.settimeout(0.2)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _read_request(self, conn):
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(4096)
            if not chunk:
                return None
            buf += chunk
        head, rest = buf.split(b"\r\n\r\n", 1)
        lines = head.decode("utf-8", errors="replace").split("\r\n")
        parts = lines[0].split(" ")
        if len(parts) < 2:
            return None
        method, raw_path = parts[0], parts[1]
        headers: dict[str, str] = {}
        for ln in lines[1:]:
            if ":" in ln:
                k, v = ln.split(":", 1)
                headers[k.strip().lower()] = v.strip()
        content_len = int(headers.get("content-length", "0") or "0")
        while len(rest) < content_len:
            chunk = conn.recv(min(65536, content_len - len(rest)))
            if not chunk:
                break
            rest += chunk
        return method, raw_path, headers, rest[:content_len]

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(2.0)
                try:
                    parsed = self._read_request(conn)
                except OSError:
                    continue
                if parsed is None:
                    continue
                method, raw_path, headers, req_body = parsed
                path = raw_path.split("?", 1)[0]
                self.requests.append((method, path))
                if (method, path) == ("POST", "/v1/ac/has"):
                    req_json = json.loads(req_body.decode("utf-8"))
                    keys = req_json.get("keys") or []
                    present = [k for k in keys if f"/v1/ac/{k}" in self.ac_store]
                    missing = [k for k in keys if f"/v1/ac/{k}" not in self.ac_store]
                    body = json.dumps({"present": present, "missing": missing}).encode("utf-8")
                    status = "200 OK"
                elif path.startswith("/v1/ac/"):
                    if method == "PUT":
                        self.ac_store[path] = req_body
                        self.put_headers.append(headers)
                        body = b'{"ok":true}'
                        status = "201 Created"
                    elif method == "GET":
                        if path in self.ac_store:
                            body = self.ac_store[path]
                            status = "200 OK"
                        else:
                            body = b'{"error":"miss"}'
                            status = "404 Not Found"
                    else:
                        body = b'{"error":"method not allowed"}'
                        status = "405 Method Not Allowed"
                else:
                    body = b'{"error":"not found"}'
                    status = "404 Not Found"
                resp = (
                    f"HTTP/1.1 {status}\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n"
                ).encode("utf-8") + body
                try:
                    conn.sendall(resp)
                except OSError:
                    pass

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2.0)
        try:
            os.unlink(self._sock_path)
        except OSError:
            pass


class PrismActionCache(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def test_scoped_cross_commit_hit_invalidation_dirty_and_opt_out(self) -> None:
        if not hasattr(socket, "AF_UNIX"):
            self.skipTest("AF_UNIX required")
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp).resolve()
            repo = root / "repo"
            (repo / "webviews" / "src").mkdir(parents=True)
            (repo / "Sources").mkdir(parents=True)
            (repo / "webviews" / "src" / "a.ts").write_text("export const x = 1;\n", encoding="utf-8")
            (repo / "Sources" / "App.swift").write_text("let a = 1\n", encoding="utf-8")
            shutil.copytree(_ensure_empty_git_tpl() / ".git", repo / ".git")
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c1"],
                check=True,
                timeout=10,
            )

            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismdWebviewsServer(sock)
            calls: list[str] = []
            fail_checks: set[str] = set()

            def fake_run(wv, check, fixit=False):
                calls.append(check)
                if check in fail_checks:
                    return (1, f"{check}: simulated failure\n")
                return (0, f"{check}: green\n")

            def invoke(extra_args=(), env_extra=None):
                buf = io.StringIO()
                env_patch = {"PRISM_DAEMON_SOCKET": sock, "WEBVIEWS_CHECKS_JOBS": "2"}
                if env_extra:
                    env_patch.update(env_extra)
                with (
                    mock.patch.dict(os.environ, env_patch, clear=False),
                    mock.patch.object(checks, "_bun_version", return_value="1.2.3"),
                    mock.patch.object(checks, "run_check", side_effect=fake_run),
                    mock.patch.object(checks, "crash_retried", side_effect=lambda w, c, rc, out, f=False: (rc, out, False)),
                    contextlib.redirect_stdout(buf),
                ):
                    rc = checks.main([
                        "--repo", str(repo), "--no-install",
                        "--only", "check:fixed-waits", "--only", "check:catalog-keys",
                        *extra_args,
                    ])
                return rc, buf.getvalue()

            try:
                # 1. Cold run executes both and populates /v1/ac/ci-webviews/<digest64> with TTL header
                rc1, out1 = invoke()
                self.assertEqual(rc1, 0, out1)
                self.assertEqual(sorted(calls), ["check:catalog-keys", "check:fixed-waits"])
                self.assertEqual(len(srv.ac_store), 2)
                self.assertTrue(all(k.startswith("/v1/ac/ci-webviews/") for k in srv.ac_store))
                self.assertTrue(all(h.get("x-prism-ttl-seconds") == "604800" for h in srv.put_headers))
                self.assertIn(("POST", "/v1/ac/has"), srv.requests)

                # 2. Warm run on same clean tree hits prismd for BOTH checks without calling run_check
                calls.clear()
                rc2, out2 = invoke()
                self.assertEqual(rc2, 0, out2)
                self.assertEqual(calls, [])
                self.assertIn("webviews checks: 2/2 cached (prismd)", out2)
                self.assertIn("webviews checks: all passed", out2)

                # 3. Cross-commit scoped hit: unrelated Swift commit keeps pure webviews check cached, invalidates cross-surface check
                (repo / "Sources" / "App.swift").write_text("let a = 2\n", encoding="utf-8")
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "Sources/App.swift"], check=True, timeout=10)
                subprocess.run(
                    ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c2-swift"],
                    check=True,
                    timeout=10,
                )
                calls.clear()
                rc3, out3 = invoke()
                self.assertEqual(rc3, 0, out3)
                self.assertEqual(calls, ["check:catalog-keys"])
                self.assertIn("webviews checks: 1/2 cached (prismd)", out3)

                # 4. Webviews edit invalidates check:fixed-waits
                (repo / "webviews" / "src" / "a.ts").write_text("export const x = 2;\n", encoding="utf-8")
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "webviews/src/a.ts"], check=True, timeout=10)
                subprocess.run(
                    ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c3-webviews"],
                    check=True,
                    timeout=10,
                )
                calls.clear()
                rc4, out4 = invoke()
                self.assertEqual(rc4, 0, out4)
                self.assertEqual(sorted(calls), ["check:catalog-keys", "check:fixed-waits"])
                self.assertNotIn("cached (prismd)", out4)

                # 5. Opt-outs (--no-prism-cache, CMUX_PRISMD_DISABLE=1, Rule #0 PRISM_DAEMON_SOCKET="") bypass cache
                for extra_args, env_override in (
                    (["--no-prism-cache"], {}),
                    ([], {"CMUX_PRISMD_DISABLE": "1"}),
                    ([], {"PRISM_DAEMON_SOCKET": ""}),
                ):
                    calls.clear()
                    rc_opt, out_opt = invoke(extra_args=extra_args, env_extra=env_override)
                    self.assertEqual(rc_opt, 0, out_opt)
                    self.assertEqual(sorted(calls), ["check:catalog-keys", "check:fixed-waits"])
                    self.assertNotIn("cached (prismd)", out_opt)

                # 6. Dirty tree fails closed (no cached hit, no write)
                (repo / "webviews" / "src" / "a.ts").write_text("export const x = 3;\n", encoding="utf-8")
                calls.clear()
                rc_dirty, out_dirty = invoke()
                self.assertEqual(rc_dirty, 0, out_dirty)
                self.assertEqual(sorted(calls), ["check:catalog-keys", "check:fixed-waits"])
                self.assertNotIn("cached (prismd)", out_dirty)
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "checkout", "--", "webviews/src/a.ts"], check=True, timeout=10)

                # 7. Failing checks are NEVER cached
                (repo / "webviews" / "src" / "a.ts").write_text("export const x = 4;\n", encoding="utf-8")
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "webviews/src/a.ts"], check=True, timeout=10)
                subprocess.run(
                    ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c4-fail"],
                    check=True,
                    timeout=10,
                )
                fail_checks.add("check:fixed-waits")
                calls.clear()
                rc_fail, _ = invoke()
                self.assertEqual(rc_fail, 1)
                fail_checks.clear()
                calls.clear()
                rc_pass, out_pass = invoke()
                self.assertEqual(rc_pass, 0, out_pass)
                # check:catalog-keys passed on c4-fail so it hits; check:fixed-waits failed so it MUST re-run!
                self.assertEqual(calls, ["check:fixed-waits"])
                self.assertIn("webviews checks: 1/2 cached (prismd)", out_pass)
            finally:
                srv.close()

    def test_bundle_matrix_scoped_cross_commit_and_ci_stable_overlay_support(self) -> None:
        if not hasattr(socket, "AF_UNIX"):
            self.skipTest("AF_UNIX required")
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp).resolve()
            repo = root / "repo"
            (repo / "webviews" / "src").mkdir(parents=True)
            (repo / "Sources").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "scripts" / "cmux-next").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "webviews" / "src" / "a.ts").write_text("export const x = 1;\n", encoding="utf-8")
            (repo / "Sources" / "App.swift").write_text("let a = 1\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "web-bundle-matrix.sh").write_text("#!/bin/sh\necho v1\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "web_bundle_typecheck.py").write_text("# v1\n", encoding="utf-8")
            (repo / "scripts" / "cmux-next" / "build-pages-web.sh").write_text("#!/bin/sh\necho b1\n", encoding="utf-8")
            shutil.copytree(_ensure_empty_git_tpl() / ".git", repo / ".git")
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "-A"], check=True, timeout=10)
            subprocess.run(
                ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c1"],
                check=True,
                timeout=10,
            )

            sock = str(root / "prismd.sock")
            srv = _FakePrismdWebviewsServer(sock)
            calls: list[str] = []

            def fake_run(_webviews: Path, check: str, fixit: bool = False) -> tuple[int, str]:
                calls.append(check)
                return 0, f"{check}: ok\n"

            def invoke():
                buf = io.StringIO()
                with (
                    mock.patch.dict(os.environ, {"PRISM_DAEMON_SOCKET": sock, "WEBVIEWS_CHECKS_JOBS": "2"}, clear=False),
                    mock.patch.object(checks, "_bun_version", return_value="1.2.3"),
                    mock.patch.object(checks, "run_check", side_effect=fake_run),
                    mock.patch.object(checks, "crash_retried", side_effect=lambda w, c, rc, out, f=False: (rc, out, False)),
                    contextlib.redirect_stdout(buf),
                ):
                    rc = checks.main([
                        "--repo", str(repo), "--no-install",
                        "--only", "check:fixed-waits",
                        "--only", "check:bundle-matrix",
                        "--only", "check:catalog-keys",
                    ])
                return rc, buf.getvalue()

            try:
                # 1. Simulate ci-stable overlay under scripts/ci/ and tests/ -> still populates & warm-hits prismd!
                (repo / "scripts" / "ci" / "overlaid_unrelated.py").write_text("# ci-stable\n", encoding="utf-8")
                (repo / "tests" / "overlaid_test.py").write_text("# ci-stable\n", encoding="utf-8")

                rc1, out1 = invoke()
                self.assertEqual(rc1, 0, out1)
                self.assertEqual(sorted(calls), ["check:bundle-matrix", "check:catalog-keys", "check:fixed-waits"])

                calls.clear()
                rc2, out2 = invoke()
                self.assertEqual(rc2, 0, out2)
                self.assertEqual(calls, [])
                self.assertIn("webviews checks: 3/3 cached (prismd)", out2)

                # 2. Unrelated Swift commit keeps BOTH check:fixed-waits AND check:bundle-matrix cached cross-commit!
                (repo / "Sources" / "App.swift").write_text("let a = 2\n", encoding="utf-8")
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "Sources/App.swift"], check=True, timeout=10)
                subprocess.run(
                    ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c2-swift"],
                    check=True,
                    timeout=10,
                )
                calls.clear()
                rc3, out3 = invoke()
                self.assertEqual(rc3, 0, out3)
                self.assertEqual(calls, ["check:catalog-keys"])
                self.assertIn("webviews checks: 2/3 cached (prismd)", out3)

                # 3. Overlaid edit to scripts/ci/web-bundle-matrix.sh invalidates check:bundle-matrix & repo-tree checks,
                #    keeping pure check:fixed-waits cached!
                (repo / "scripts" / "ci" / "web-bundle-matrix.sh").write_text("#!/bin/sh\necho v2-overlay\n", encoding="utf-8")
                calls.clear()
                rc4, out4 = invoke()
                self.assertEqual(rc4, 0, out4)
                self.assertEqual(sorted(calls), ["check:bundle-matrix", "check:catalog-keys"])
                self.assertIn("webviews checks: 1/3 cached (prismd)", out4)

                # 4. Dirty file outside scripts/ci and tests STILL fails closed!
                (repo / "Sources" / "App.swift").write_text("let a = 3 // dirty\n", encoding="utf-8")
                calls.clear()
                rc5, out5 = invoke()
                self.assertEqual(rc5, 0, out5)
                self.assertEqual(sorted(calls), ["check:bundle-matrix", "check:catalog-keys", "check:fixed-waits"])
                self.assertNotIn("cached (prismd)", out5)
            finally:
                srv.close()


class BaseVerdictCacheTests(unittest.TestCase):
    """Fail-closed 2-tier base-replay verdict cache (L1 prismd + L2 shared host disk) skips BaseTree
    git worktree checkout + base execution on recurring base reds (e.g. check:catalog-unused base debt)."""

    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def _git(self, repo: Path, *args: str) -> str:
        return subprocess.check_output(
            ["git", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "-C", str(repo), *args],
            text=True,
            timeout=10,
        ).strip()

    def test_base_cache_l1_l2_cross_base_new_script_and_fail_closed(self) -> None:
        if not hasattr(socket, "AF_UNIX"):
            self.skipTest("AF_UNIX required")
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp).resolve()
            repo = root / "repo"
            (repo / "webviews" / "src").mkdir(parents=True)
            (repo / "webviews" / "scripts").mkdir(parents=True)
            (repo / "Sources").mkdir(parents=True)
            (repo / "webviews" / "src" / "a.ts").write_text("export const x = 1;\n", encoding="utf-8")
            (repo / "webviews" / "scripts" / "check-design-tokens.ts").write_text("// v1\n", encoding="utf-8")
            (repo / "Sources" / "App.swift").write_text("let a = 1\n", encoding="utf-8")
            shutil.copytree(_ensure_empty_git_tpl() / ".git", repo / ".git")
            self._git(repo, "add", "-A")
            self._git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "base1")
            base1 = self._git(repo, "rev-parse", "HEAD")

            # Advance base touching unrelated Swift only (webviews tree unchanged -> cross-base hit for pure checks).
            (repo / "Sources" / "App.swift").write_text("let a = 2\n", encoding="utf-8")
            self._git(repo, "add", "Sources/App.swift")
            self._git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "base2-swift")
            base2 = self._git(repo, "rev-parse", "HEAD")

            # PR commit touching webviews (so HEAD check re-runs and fails on pre-existing base debt).
            (repo / "webviews" / "src" / "a.ts").write_text("export const x = 2;\n", encoding="utf-8")
            self._git(repo, "add", "webviews/src/a.ts")
            self._git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "pr-head")

            sock = str(root / "prismd.sock")
            disk_cache = root / "disk-base-cache"
            srv = _FakePrismdWebviewsServer(sock)
            base_wv_dir = root / "fake-base-wt" / "webviews"
            (base_wv_dir / "scripts").mkdir(parents=True)
            (base_wv_dir / "scripts" / "check-design-tokens.ts").write_text("// base\n", encoding="utf-8")
            base_wt_calls: list[str] = []
            base_run_calls: list[str] = []
            base_has_ui_review = False
            simulate_base_killed = False

            class TrackingBase:
                def __init__(self, r, b):
                    self.r, self.b = r, b

                def webviews(self):
                    base_wt_calls.append(self.b)
                    return base_wv_dir

                def close(self):
                    pass

            def fake_run(wv: Path, check: str, fixit: bool = False):
                if wv == base_wv_dir:
                    base_run_calls.append(check)
                    return (1, f"{base_wv_dir.parent}/webviews/a.xcstrings: unused key foo\n")
                return (1, f"{repo}/webviews/a.xcstrings: unused key foo\n")

            def fake_crash_retried(wv, check, code, out, fixit=False):
                if wv == base_wv_dir and simulate_base_killed:
                    return (137, out, True)
                return (code, out, False)

            def invoke(base_sha: str, selected: list[str], extra_args=(), env_extra=None):
                buf = io.StringIO()
                env_patch = {
                    "PRISM_DAEMON_SOCKET": sock,
                    "CMUX_WEBVIEWS_BASE_CACHE_DIR": str(disk_cache),
                    "CMUX_WEBVIEWS_BASE_CACHE": "1",
                    "WEBVIEWS_CHECKS_JOBS": "2",
                }
                if env_extra:
                    env_patch.update(env_extra)
                with (
                    mock.patch.dict(os.environ, env_patch, clear=False),
                    mock.patch.object(checks, "_bun_version", return_value="1.4.4"),
                    mock.patch.object(checks, "BaseTree", TrackingBase),
                    mock.patch.object(checks, "run_check", side_effect=fake_run),
                    mock.patch.object(checks, "crash_retried", side_effect=fake_crash_retried),
                    mock.patch.object(checks, "lint_module", return_value=mock.MagicMock(crash_note=lambda m: f"crashed: {m}")),
                    contextlib.redirect_stdout(buf),
                ):
                    rc = checks.main([
                        "--repo", str(repo), "--no-install", "--base", base_sha,
                        *[arg for c in selected for arg in ("--only", c)],
                        *extra_args,
                    ])
                return rc, buf.getvalue()

            try:
                # 1. Cold run on base1 populates BOTH L1 prismd (/v1/ac/ci-webviews-base/...) and L2 disk cache.
                rc1, out1 = invoke(base1, ["check:catalog-unused", "check:design-tokens"])
                self.assertEqual(rc1, 0, out1)
                self.assertEqual(base_wt_calls, [base1])
                self.assertEqual(sorted(base_run_calls), ["check:catalog-unused", "check:design-tokens"])
                self.assertTrue(any(k.startswith("/v1/ac/ci-webviews-base/") for k in srv.ac_store))
                self.assertTrue(any(disk_cache.glob("*.json")))

                # 2. Warm run on same base1 hits L1 prismd -> ZERO BaseTree.webviews() and ZERO base run_check()!
                base_wt_calls.clear()
                base_run_calls.clear()
                rc2, out2 = invoke(base1, ["check:catalog-unused", "check:design-tokens"])
                self.assertEqual(rc2, 0, out2)
                self.assertEqual(base_wt_calls, [])
                self.assertEqual(base_run_calls, [])
                self.assertIn("2/2 base comparison(s) cached (base-cache)", out2)
                self.assertIn("fails on the base", out2)

                # 3. Cross-base hit on base2 (unrelated Swift commit): pure check:design-tokens hits cross-base,
                #    while cross-surface check:catalog-unused misses and replays on base2.
                base_wt_calls.clear()
                base_run_calls.clear()
                rc3, out3 = invoke(base2, ["check:catalog-unused", "check:design-tokens"])
                self.assertEqual(rc3, 0, out3)
                self.assertEqual(base_wt_calls, [base2])
                self.assertEqual(base_run_calls, ["check:catalog-unused"])
                self.assertIn("1/2 base comparison(s) cached (base-cache)", out3)

                # 4. L2 disk fallback when Rule #0 disables prismd (PRISM_DAEMON_SOCKET=""): still 0 worktree adds!
                base_wt_calls.clear()
                base_run_calls.clear()
                rc4, out4 = invoke(base1, ["check:catalog-unused"], env_extra={"PRISM_DAEMON_SOCKET": ""})
                self.assertEqual(rc4, 0, out4)
                self.assertEqual(base_wt_calls, [])
                self.assertEqual(base_run_calls, [])
                self.assertIn("1/1 base comparison(s) cached (base-cache)", out4)

                # 5. New-script transition (check:ui-review absent on base) cached & replayed cleanly!
                base_wt_calls.clear()
                base_run_calls.clear()
                rc5a, out5a = invoke(base1, ["check:ui-review"])
                self.assertEqual(rc5a, 0, out5a)
                self.assertEqual(base_wt_calls, [base1])
                self.assertEqual(base_run_calls, [])
                self.assertIn("is new; base has no command", out5a)
                base_wt_calls.clear()
                rc5b, out5b = invoke(base1, ["check:ui-review"])
                self.assertEqual(rc5b, 0, out5b)
                self.assertEqual(base_wt_calls, [])
                self.assertIn("is new; base has no command", out5b)
                self.assertIn("1/1 base comparison(s) cached (base-cache)", out5b)

                # 6. Opt-out CMUX_WEBVIEWS_BASE_CACHE=0 bypasses both L1 & L2.
                base_wt_calls.clear()
                base_run_calls.clear()
                rc6, out6 = invoke(base1, ["check:catalog-unused"], env_extra={"CMUX_WEBVIEWS_BASE_CACHE": "0"})
                self.assertEqual(rc6, 0, out6)
                self.assertEqual(base_wt_calls, [base1])
                self.assertEqual(base_run_calls, ["check:catalog-unused"])
                self.assertNotIn("base comparison(s) cached", out6)

                # 7. Killed base runs are NEVER cached (fail-closed).
                simulate_base_killed = True
                base_wt_calls.clear()
                base_run_calls.clear()
                rc7a, _ = invoke(base2, ["check:catalog-keys"])
                self.assertEqual(rc7a, 1)
                simulate_base_killed = False
                base_wt_calls.clear()
                base_run_calls.clear()
                rc7b, out7b = invoke(base2, ["check:catalog-keys"])
                self.assertEqual(rc7b, 0, out7b)
                self.assertEqual(base_wt_calls, [base2])
                self.assertEqual(base_run_calls, ["check:catalog-keys"])
            finally:
                srv.close()

    def test_base_tree_uses_parallel_checkout_and_reuses_unchanged_strings(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp).resolve()
            repo = root / "repo"
            (repo / "webviews" / "generated").mkdir(parents=True)
            (repo / "webviews" / "src").mkdir(parents=True)
            (repo / "webviews" / "package.json").write_text('{"name":"w"}\n', encoding="utf-8")
            (repo / "webviews" / "src" / "a.ts").write_text("export const x = 1;\n", encoding="utf-8")
            shutil.copytree(_ensure_empty_git_tpl() / ".git", repo / ".git")
            self._git(repo, "add", "-A")
            self._git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "base")
            base_sha = self._git(repo, "rev-parse", "HEAD")
            (repo / "webviews" / "generated" / "strings.json").write_text('{"k":"v"}\n', encoding="utf-8")

            recorded_cmds: list[list[str]] = []
            real_run = subprocess.run

            def spy_run(cmd, *a, **kw):
                if isinstance(cmd, list) and "worktree" in cmd and "add" in cmd:
                    recorded_cmds.append(list(cmd))
                return real_run(cmd, *a, **kw)

            with (
                mock.patch.object(checks.subprocess, "run", side_effect=spy_run),
                mock.patch.object(checks, "shares_deps", return_value=True),
                mock.patch.object(checks, "generate_strings", side_effect=AssertionError("should reuse strings.json")),
            ):
                (repo / "webviews" / "node_modules").mkdir()
                bt = checks.BaseTree(repo, base_sha)
                try:
                    base_wv = bt.webviews()
                    self.assertIsNotNone(base_wv)
                    self.assertTrue((base_wv / "generated" / "strings.json").is_file())
                    self.assertEqual((base_wv / "generated" / "strings.json").read_text(encoding="utf-8"), '{"k":"v"}\n')
                finally:
                    bt.close()
            self.assertEqual(len(recorded_cmds), 1)
            cmd = recorded_cmds[0]
            self.assertIn("checkout.workers=0", cmd)
            self.assertIn("gc.auto=0", cmd)
            self.assertIn("maintenance.auto=false", cmd)

    def test_base_tree_sparse_webviews_checks_out_only_webviews_and_widens_on_ensure_full(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="wv-bt-sp-") as td:
            repo = Path(td) / "repo"
            (repo / "webviews" / "generated").mkdir(parents=True)
            (repo / "webviews" / "src").mkdir(parents=True)
            (repo / "other_pkg").mkdir(parents=True)
            (repo / "webviews" / "package.json").write_text('{"name":"w"}\n', encoding="utf-8")
            (repo / "webviews" / "src" / "a.ts").write_text("export const x = 1;\n", encoding="utf-8")
            (repo / "other_pkg" / "outside.txt").write_text("outside\n", encoding="utf-8")
            shutil.copytree(_ensure_empty_git_tpl() / ".git", repo / ".git")
            self._git(repo, "add", "-A")
            self._git(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "base")
            base_sha = self._git(repo, "rev-parse", "HEAD")
            (repo / "webviews" / "generated" / "strings.json").write_text('{"k":"v"}\n', encoding="utf-8")
            (repo / "webviews" / "node_modules").mkdir()

            with (
                mock.patch.object(checks, "shares_deps", return_value=True),
                mock.patch.object(checks, "generate_strings", side_effect=AssertionError("should reuse strings.json")),
            ):
                bt = checks.BaseTree(repo, base_sha)
                bt.set_sparse_webviews(True)
                try:
                    base_wv = bt.webviews()
                    self.assertIsNotNone(base_wv)
                    assert base_wv is not None
                    self.assertTrue((base_wv / "src" / "a.ts").is_file())
                    self.assertTrue((base_wv / "generated" / "strings.json").is_file())
                    # Sparse checkout omits directories outside webviews/.
                    self.assertFalse((base_wv.parent / "other_pkg" / "outside.txt").exists())
                    # Widening via ensure_full() materializes the rest of the tree in-place.
                    full_wv = bt.ensure_full()
                    self.assertEqual(full_wv, base_wv)
                    self.assertTrue((base_wv.parent / "other_pkg" / "outside.txt").is_file())
                finally:
                    bt.close()
            wt_list = self._git(repo, "worktree", "list", "--porcelain")
            self.assertEqual(wt_list.count("worktree "), 1)

def _run_pool_case(item: tuple[str, str]) -> tuple[str, str, int, list[tuple[str, str]], list[tuple[str, str]], list[tuple[str, str]]]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _run_parallel_main() -> bool:
    import multiprocessing as mp  # noqa: PLC0415
    if (
        len(sys.argv) > 1
        or os.environ.get("TEST_FAST_GATE_WEBVIEWS_TEMP_KEYS_SERIAL") == "1"
        or sys.platform == "win32"
        or "fork" not in mp.get_all_start_methods()
    ):
        return False
    loader = unittest.defaultTestLoader
    items: list[tuple[str, str]] = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, os.cpu_count() or 1, len(items))
    if workers <= 1:
        return False
    t0 = time.monotonic()
    setUpModule()
    try:
        ctx = mp.get_context("fork")
        with ctx.Pool(processes=workers) as pool:
            rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    finally:
        tearDownModule()
    dt = time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    sys.stderr.write(f"OK{suffix}\n")


    return True



class LazyOverlayDigestTests(unittest.TestCase):
    def test_lazy_overlay_digest_skipped_for_scoped_checks_and_single_git_status_handles_symlinks(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="fgwc-ovl-") as td:
            repo = Path(td) / "repo"
            (repo / "webviews" / "src").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "webviews" / "src" / "a.ts").write_text("export const a = 1;\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "helper.sh").write_text("#!/bin/sh\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(
                [
                    "git", "-C", str(repo),
                    "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                    "commit", "-qm", "init",
                ],
                check=True,
            )

            called: list[bool] = []
            def _spy_overlay() -> str:
                called.append(True)
                return checks._prism_overlay_digest(repo)

            pure_check = next(iter(checks._PRISM_PURE_WEBVIEWS_CHECKS))
            keys = checks._prism_build_head_cache_keys(
                repo, repo / "webviews", [pure_check], fixit=True, overlay_digest_fn=_spy_overlay
            )
            self.assertIn(pure_check, keys)
            self.assertEqual(called, [], "scoped webviews checks must not invoke _prism_overlay_digest")

            # Fallback tier ("repo-tree") invokes lazy overlay digest once.
            keys_fb = checks._prism_build_head_cache_keys(
                repo, repo / "webviews", ["__unknown_fallback_check__"], fixit=True, overlay_digest_fn=_spy_overlay
            )
            self.assertIn("__unknown_fallback_check__", keys_fb)
            self.assertEqual(len(called), 1)

            # Single-process _prism_overlay_digest detects edits, ignores __pycache__, and fails closed on symlinks.
            d_clean = checks._prism_overlay_digest(repo)
            self.assertTrue(d_clean)
            (repo / "scripts" / "ci" / "__pycache__").mkdir()
            (repo / "scripts" / "ci" / "__pycache__" / "x.pyc").write_bytes(b"pyc")
            self.assertEqual(checks._prism_overlay_digest(repo), d_clean)
            (repo / "scripts" / "ci" / "helper.sh").write_text("#!/bin/sh\n# v2\n", encoding="utf-8")
            d_mod = checks._prism_overlay_digest(repo)
            self.assertTrue(d_mod and d_mod != d_clean)
            os.symlink(str(repo / "webviews" / "src" / "a.ts"), str(repo / "scripts" / "ci" / "bad_link"))
            self.assertEqual(checks._prism_overlay_digest(repo), "")

if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
