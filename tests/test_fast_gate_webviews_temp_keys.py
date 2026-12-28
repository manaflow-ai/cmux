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
import os
import threading
import time
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_webviews_checks as checks  # noqa: E402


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
        events: list[tuple[str, float]] = []
        t0 = time.monotonic()

        class FakeBase:
            def __init__(self, repo, base):
                pass

            def webviews(self):
                events.append(("base_prep_start", time.monotonic() - t0))
                time.sleep(0.15)
                events.append(("base_prep_end", time.monotonic() - t0))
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
                events.append((f"base_{check}_start", time.monotonic() - t0))
                time.sleep(0.15)
                events.append((f"base_{check}_end", time.monotonic() - t0))
                return (1, "webviews/a.xcstrings: unused key foo\n")
            if check == "check:bundle-matrix":
                time.sleep(0.35)
                events.append(("merge_bundle_end", time.monotonic() - t0))
                return (0, "web bundle matrix: green\n")
            time.sleep(0.02)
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
        elapsed = time.monotonic() - t0
        self.assertEqual(rc, 0, buf.getvalue())
        self.assertIn("webviews checks: check:catalog-unused fails on the base", buf.getvalue())
        self.assertIn("web bundle matrix: green", buf.getvalue())
        ev = dict(events)
        self.assertLess(ev["base_prep_start"], ev["merge_bundle_end"],
                        f"base prep must start before slow merge check finishes: {events}")
        self.assertLess(elapsed, 0.55, f"expected overlap to finish near 0.35s, took {elapsed:.3f}s ({events})")


if __name__ == "__main__":
    unittest.main()
