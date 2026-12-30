#!/usr/bin/env python3
"""Hermetic tests for fast_gate_verify_local.py per-check cross-commit prismd Action Caching."""

from __future__ import annotations

import contextlib
import http.server
import io
import json
import os
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_verify_local as mod  # noqa: E402


_GIT_ENV_ON = False
_GIT_ENV_PATCH = None


def _git_env() -> dict[str, str]:
    return {
        **os.environ,
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
    }


def setUpModule() -> None:
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
    _GIT_ENV_PATCH.start()


def tearDownModule() -> None:
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    if _GIT_ENV_PATCH is not None:
        _GIT_ENV_PATCH.stop()
        _GIT_ENV_PATCH = None


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        [
            "git",
            "-C",
            str(repo),
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "maintenance.auto=false",
            "-c",
            "gc.auto=0",
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
            *args,
        ],
        env=_git_env(),
        check=True,
        capture_output=True,
        text=True,
    ).stdout


class _FakePrismdVerifyLocalServer:
    """Threaded AF_UNIX HTTP server speaking /v1/ac/has and /v1/ac/ci-verify-local/<digest>."""

    def __init__(self, sock_path: str) -> None:
        self.sock_path = sock_path
        self.store: dict[str, bytes] = {}
        self.has_calls: list[list[str]] = []
        self.put_calls: list[tuple[str, str | None]] = []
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
                parent.put_calls.append((key, self.headers.get("X-Prism-TTL-Seconds")))
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

        class _UnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            allow_reuse_address = True
            daemon_threads = True

        self._srv = _UnixHTTPServer(sock_path, _Handler)
        self._thread = threading.Thread(target=self._srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=2)


class VerifyLocalPrismCacheTests(unittest.TestCase):
    def _make_repo(self, root: Path, counter: Path) -> str:
        (root / "scripts").mkdir(parents=True)
        (root / "a").mkdir()
        (root / "b").mkdir()
        (root / ".gitignore").write_text("__pycache__/\n*.pyc\n", encoding="utf-8")
        (root / "scripts" / "check_a.py").write_text(
            "import pathlib, sys\n"
            f"open({str(counter)!r}, 'a').write('a' + chr(10))\n"
            "txt = pathlib.Path('a/data.txt').read_text().strip()\n"
            "print(f'check_a:{txt}')\n"
            "sys.exit(1 if 'FAIL' in txt else 0)\n",
            encoding="utf-8",
        )
        (root / "scripts" / "check_b.py").write_text(
            "import pathlib, sys\n"
            f"open({str(counter)!r}, 'a').write('b' + chr(10))\n"
            "txt = pathlib.Path('b/data.txt').read_text().strip()\n"
            "print(f'check_b:{txt}')\n"
            "sys.exit(1 if 'FAIL' in txt else 0)\n",
            encoding="utf-8",
        )
        (root / "scripts" / "check_diff.py").write_text(
            "# git diff check must fail closed and never cache\n"
            f"open({str(counter)!r}, 'a').write('diff' + chr(10))\n"
            "print('check_diff:ok')\n",
            encoding="utf-8",
        )
        (root / "scripts" / "verify-local.py").write_text(
            "CHECKS = [\n"
            "    ('alpha', 'a', False, ['python3', 'scripts/check_a.py']),\n"
            "    ('beta', 'b', False, ['python3', 'scripts/check_b.py']),\n"
            "    ('diffcheck', 'd', False, ['python3', 'scripts/check_diff.py']),\n"
            "]\n"
            "CHECK_INPUTS = {\n"
            "    'alpha': ('a/*',),\n"
            "    'beta': ('b/*',),\n"
            "    'diffcheck': ('a/*',),\n"
            "}\n",
            encoding="utf-8",
        )
        (root / "a" / "data.txt").write_text("ok-a1\n", encoding="utf-8")
        (root / "b" / "data.txt").write_text("ok-b1\n", encoding="utf-8")
        _git(root, "init", "-q")
        _git(root, "add", "-A")
        _git(root, "commit", "-q", "-m", "base")
        return _git(root, "rev-parse", "HEAD").strip()

    def test_cold_warm_cross_commit_and_diff_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="vl-prism-") as td:
            root = Path(td) / "repo"
            counter = Path(td) / "runs.log"
            base_sha = self._make_repo(root, counter)
            # Commit 1 modifies both a/data.txt and b/data.txt so all 3 checks are selected.
            (root / "a" / "data.txt").write_text("ok-a2\n", encoding="utf-8")
            (root / "b" / "data.txt").write_text("ok-b2\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "pr-v1")

            srv = _FakePrismdVerifyLocalServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_VERIFY_LOCAL_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
            }

            # 1. Cold run: all 3 run; only alpha & beta stored (diffcheck fails closed).
            out1 = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=False), contextlib.redirect_stdout(out1):
                rc1 = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc1, 0, out1.getvalue())
            self.assertEqual(sorted(counter.read_text().splitlines()), ["a", "b", "diff"])
            self.assertEqual(len(srv.has_calls), 1)
            self.assertEqual(len(srv.has_calls[0]), 2)
            self.assertTrue(all(k.startswith("ci-verify-local/") for k in srv.has_calls[0]))
            self.assertEqual(len(srv.put_calls), 2)
            self.assertTrue(all(ttl == "604800" for _, ttl in srv.put_calls))
            self.assertNotIn("cached (prismd)", out1.getvalue())

            # 2. Warm run: alpha & beta hit cache (0 re-runs), diffcheck still runs live.
            counter.write_text("")
            out2 = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=False), contextlib.redirect_stdout(out2):
                rc2 = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc2, 0, out2.getvalue())
            self.assertEqual(counter.read_text().splitlines(), ["diff"])
            self.assertIn("static checks: 2/3 check(s) cached (prismd)", out2.getvalue())

            # 3. Cross-commit edit to b/data.txt only: alpha STAYS cached, beta re-runs!
            (root / "b" / "data.txt").write_text("ok-b3\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "pr-v2-beta")
            counter.write_text("")
            out3 = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=False), contextlib.redirect_stdout(out3):
                rc3 = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc3, 0, out3.getvalue())
            self.assertEqual(sorted(counter.read_text().splitlines()), ["b", "diff"])
            self.assertIn("static checks: 1/3 check(s) cached (prismd)", out3.getvalue())

    def test_base_failure_cached_and_skips_base_worktree(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="vl-base-") as td:
            root = Path(td) / "repo"
            counter = Path(td) / "runs.log"
            base_sha = self._make_repo(root, counter)
            # Make base itself fail alpha (base debt), then edit a/data.txt on PR still failing.
            (root / "a" / "data.txt").write_text("FAIL-base\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "base-red")
            red_base = _git(root, "rev-parse", "HEAD").strip()
            (root / "a" / "data.txt").write_text("FAIL-pr\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "pr-red")

            srv = _FakePrismdVerifyLocalServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_VERIFY_LOCAL_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
            }

            def fake_base_wt(repo_arg, base_arg, pats, into):
                into.mkdir(parents=True, exist_ok=True)
                subprocess.run(["git", "-C", str(repo_arg), "worktree", "add", "--detach", "--quiet", str(into), base_arg], check=True)
                return True

            # Cold run populates both HEAD and BASE fail entries.
            out1 = io.StringIO()
            with mock.patch.object(mod, "base_worktree", side_effect=fake_base_wt), \
                    mock.patch.dict(os.environ, env, clear=False), \
                    contextlib.redirect_stdout(out1):
                rc1 = mod.main(["--base", red_base, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc1, 0, out1.getvalue())
            self.assertIn("fails on BASE", out1.getvalue())

            # Warm run hits BOTH HEAD and BASE cache -> base_worktree must NOT be called!
            counter.write_text("")
            out2 = io.StringIO()
            with mock.patch.object(mod, "base_worktree", side_effect=AssertionError("must not make base worktree")), \
                    mock.patch.dict(os.environ, env, clear=False), \
                    contextlib.redirect_stdout(out2):
                rc2 = mod.main(["--base", red_base, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc2, 0, out2.getvalue())
            self.assertEqual(counter.read_text().splitlines(), ["diff"])
            self.assertIn("1/1 base check(s) cached (prismd)", out2.getvalue())
            self.assertIn("fails on BASE", out2.getvalue())

    def test_opt_outs_rule0_and_dirty_tree_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="vl-opt-") as td:
            root = Path(td) / "repo"
            counter = Path(td) / "runs.log"
            base_sha = self._make_repo(root, counter)
            (root / "b" / "data.txt").write_text("ok-b2\n", encoding="utf-8")
            _git(root, "add", "-A")
            _git(root, "commit", "-q", "-m", "pr-b")

            srv = _FakePrismdVerifyLocalServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            base_env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_VERIFY_LOCAL_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
            }
            with mock.patch.dict(os.environ, base_env, clear=False), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)]), 0)
            self.assertEqual(len(srv.store), 1)

            self.assertEqual(mod._prism_resolve_socket({"PRISM_DAEMON_SOCKET": "", "CMUX_PRISMD_SOCKET": srv.sock_path}), "")

            opt_outs = [
                ({}, ["--no-prism-cache"]),
                ({"CMUX_PRISMD_DISABLE": "1"}, []),
                ({"PRISM_DAEMON_SOCKET": ""}, []),
                ({"CMUX_VERIFY_LOCAL_NO_PRISM_CACHE": "1"}, []),
                ({"CMUX_NEW_RED_ONLY_RECHECK_PATHS": "b/data.txt"}, []),
            ]
            for extra_env, extra_args in opt_outs:
                counter.write_text("")
                has_before = len(srv.has_calls)
                out = io.StringIO()
                with mock.patch.dict(os.environ, {**base_env, **extra_env}, clear=False), contextlib.redirect_stdout(out):
                    rc = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root), *extra_args])
                self.assertEqual(rc, 0, out.getvalue())
                self.assertEqual(counter.read_text().splitlines(), ["b"])
                self.assertEqual(len(srv.has_calls), has_before)
                self.assertNotIn("cached (prismd)", out.getvalue())

            # Dirty working tree fails closed
            (root / "b" / "data.txt").write_text("ok-b2-dirty\n", encoding="utf-8")
            counter.write_text("")
            out_d = io.StringIO()
            with mock.patch.dict(os.environ, base_env, clear=False), contextlib.redirect_stdout(out_d):
                rc_d = mod.main(["--base", base_sha, "--merge", "HEAD", "--repo", str(root)])
            self.assertEqual(rc_d, 0, out_d.getvalue())
            self.assertEqual(counter.read_text().splitlines(), ["b"])
            self.assertNotIn("cached (prismd)", out_d.getvalue())


    def test_base_key_skips_overlay_walk_when_check_patterns_exclude_overlay_roots(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="fgvl-scope-") as td:
            root = Path(td)
            repo = root / "repo"
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "Packages" / "Demo").mkdir(parents=True)
            (repo / "scripts" / "check_demo.py").write_text("print('ok')\n", encoding="utf-8")
            (repo / "Packages" / "Demo" / "a.swift").write_text("let a = 1\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "unrelated.py").write_text("x = 1\n", encoding="utf-8")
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
            rev = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, check=True
            ).stdout.strip()
            by_name = {"demo": ["python3", "scripts/check_demo.py"]}
            inputs = {"demo": ("Packages/Demo/**",)}

            called = []
            def fail_if_walked() -> str:
                called.append(True)
                return mod._prism_base_overlay_digest(repo)

            k1 = mod._prism_build_check_keys(
                repo, rev, ["demo"], by_name, inputs, mode="base", overlay_digest_fn=fail_if_walked
            )
            self.assertIn("demo", k1)
            self.assertEqual(called, [], "non-overlay check must not walk scripts/ci and tests")

            # Check declaring tests/** MUST invoke lazy overlay digest and reflect overlay edits.
            by_name_t = {"test-check": ["python3", "scripts/check_demo.py"]}
            inputs_t = {"test-check": ("tests/**",)}
            kt1 = mod._prism_build_check_keys(
                repo, rev, ["test-check"], by_name_t, inputs_t, mode="base", overlay_digest_fn=fail_if_walked
            )
            self.assertIn("test-check", kt1)
            self.assertEqual(len(called), 1)
            (repo / "tests" / "overlay_edit.py").write_text("y = 2\n", encoding="utf-8")
            kt2 = mod._prism_build_check_keys(
                repo, rev, ["test-check"], by_name_t, inputs_t, mode="base", overlay_digest_fn=fail_if_walked
            )
            self.assertNotEqual(kt1["test-check"], kt2["test-check"])


def _run_one_parallel_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel():
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get('CMUX_TEST_VERIFY_LOCAL_PRISM_CACHE_SERIAL') == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 2:
        return
    started = _time.monotonic()
    setup_mod = globals().get("setUpModule")
    teardown_mod = globals().get("tearDownModule")
    if callable(setup_mod):
        setup_mod()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        if callable(teardown_mod):
            teardown_mod()
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
