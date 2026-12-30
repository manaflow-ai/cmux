#!/usr/bin/env python3
"""Hermetic tests for fast_gate_static_checks.py base-verdict cache (disk + prismd) and green-merge skip."""

from __future__ import annotations

import contextlib
import io
import multiprocessing.util
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_static_checks as mod  # noqa: E402


def _git_iso_env() -> dict[str, str]:
    env = dict(os.environ)
    env["GIT_CONFIG_GLOBAL"] = os.devnull
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    return env


_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False
_SC_TPL: Path | None = None
_SC_TPL_PID: int | None = None


def _ensure_sc_tpl() -> Path:
    global _SC_TPL, _SC_TPL_PID
    if _SC_TPL is not None and _SC_TPL.exists():
        return _SC_TPL
    tpl = Path(tempfile.mkdtemp(prefix="sc-base-cache-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True),
        exitpriority=0,
    )
    r1 = tpl / "one-dir"
    (r1 / "scripts/ci").mkdir(parents=True)
    (r1 / "tests").mkdir()
    (r1 / "x").mkdir()
    git(r1, "init", "-q", "--template=")
    (r1 / "x/f.txt").write_text("debt-line\n", encoding="utf-8")
    git(r1, "add", "-A")
    git(r1, "commit", "-q", "-m", "parent")
    git(r1, "commit", "-q", "--allow-empty", "-m", "base")
    git(r1, "commit", "-q", "--allow-empty", "-m", "head")
    git(r1, "repack", "-a", "-d", "-q")

    r2 = tpl / "two-dir"
    (r2 / "scripts/ci").mkdir(parents=True)
    (r2 / "tests").mkdir()
    (r2 / "x").mkdir()
    (r2 / "y").mkdir()
    git(r2, "init", "-q", "--template=")
    (r2 / ".gitignore").write_text("__pycache__/\n*.pyc\n", encoding="utf-8")
    (r2 / "x/a.txt").write_text("alpha-v1\n", encoding="utf-8")
    (r2 / "y/b.txt").write_text("beta-v1\n", encoding="utf-8")
    git(r2, "add", "-A")
    git(r2, "commit", "-q", "-m", "base")
    git(r2, "commit", "-q", "--allow-empty", "-m", "head")
    git(r2, "repack", "-a", "-d", "-q")

    _SC_TPL = tpl
    _SC_TPL_PID = owner_pid
    return tpl


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True
    _ensure_sc_tpl()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()


def git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args],
        check=True, capture_output=True, text=True, env=_git_iso_env(),
    ).stdout


class StaticChecksBaseCacheTests(unittest.TestCase):
    def _make_repo(self, root: Path) -> None:
        shutil.copytree(_ensure_sc_tpl() / "one-dir", root)

    def test_second_run_on_same_base_hits_cache_and_skips_export(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            cache_dir = Path(td) / "cache"
            self._make_repo(root)
            changed = Path(td) / "changed.txt"
            changed.write_text("x/f.txt\n", encoding="utf-8")
            guards = [
                ("debt guard", ["/bin/sh", "-c", "printf '%s/x/f.txt:1: base debt\n' '{root}'; exit 1"], ("x/",)),
                ("green guard", ["/bin/sh", "-c", "printf 'ok\n'"], ("x/",)),
            ]
            orig_export = mod.export
            export_calls = 0

            def counting_export(repo, rev, into):
                nonlocal export_calls
                export_calls += 1
                return orig_export(repo, rev, into)

            env_patch = {
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_STATIC_CHECKS_BASE_CACHE_DIR": str(cache_dir),
                "PRISM_DAEMON_SOCKET": str(Path(td) / "no-prismd.sock"),
                "CMUX_PRISMD_SOCKET": str(Path(td) / "no-prismd.sock"),
            }
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.object(mod, "export", side_effect=counting_export), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                out1 = io.StringIO()
                with contextlib.redirect_stdout(out1):
                    rc1 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc1, 0, out1.getvalue())
                self.assertEqual(export_calls, 1)

                # Second run against the exact same base + overlay: 0 exports, identical base-debt verdict!
                out2 = io.StringIO()
                with contextlib.redirect_stdout(out2):
                    rc2 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc2, 0, out2.getvalue())
                self.assertEqual(export_calls, 1, "warm base cache must skip git archive export")
                self.assertIn("fail (base debt)", out2.getvalue())

                # Overlay change invalidates cache fail-closed!
                (root / "scripts/ci/overlay_file.py").write_text("# changed overlay\n", encoding="utf-8")
                out3 = io.StringIO()
                with contextlib.redirect_stdout(out3):
                    rc3 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc3, 0, out3.getvalue())
                self.assertEqual(export_calls, 2, "overlay change must invalidate base cache")

    def test_new_red_on_cached_base_still_fails_and_catches_regression(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            cache_dir = Path(td) / "cache"
            self._make_repo(root)
            changed = Path(td) / "changed.txt"
            changed.write_text("x/f.txt\n", encoding="utf-8")
            guards = [
                ("debt guard", ["/bin/sh", "-c", "cat '{root}/x/f.txt'; printf '\n'; exit 1"], ("x/",)),
            ]
            env_patch = {
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_STATIC_CHECKS_BASE_CACHE_DIR": str(cache_dir),
                "PRISM_DAEMON_SOCKET": str(Path(td) / "no-prismd.sock"),
                "CMUX_PRISMD_SOCKET": str(Path(td) / "no-prismd.sock"),
            }
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                # Warm cache with base = "debt-line"
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)]), 0)

                # Now add a new finding on head (keeping the exact same base HEAD^1) -> MUST fail using cached base!
                (root / "x/f.txt").write_text("debt-line\nnew-pr-bug\n", encoding="utf-8")
                git(root, "commit", "-q", "-am", "add-bug")
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    rc = mod.main(["--repo", str(root), "--base", "HEAD~2", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc, 1, out.getvalue())
                self.assertIn("adds 1 finding(s)", out.getvalue())

    def test_cold_run_skips_on_base_for_fast_green_merge_guards(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = (Path(td) / "repo").resolve()
            self._make_repo(root)
            changed = Path(td) / "changed.txt"
            changed.write_text("x/f.txt\n", encoding="utf-8")
            marker = Path(td) / "base-ran.txt"
            guards = [
                (
                    "fast green",
                    ["/bin/sh", "-c", f"if [ {shlex.quote(str(root))} != '{{root}}' ]; then printf 'ran' > {shlex.quote(str(marker))}; fi"],
                    ("x/",),
                ),
            ]
            orig_export = mod.export

            def slow_export(repo, rev, into):
                time.sleep(0.35)
                return orig_export(repo, rev, into)

            env_patch = {"CMUX_STATIC_CHECKS_BASE_CACHE": "0"}
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.object(mod, "export", side_effect=slow_export), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                with contextlib.redirect_stdout(io.StringIO()):
                    rc = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc, 0)
                self.assertFalse(marker.exists(), "on_base must not spawn when merge guard already passed")



    def test_prismd_unix_socket_l1_put_and_get_round_trip(self) -> None:
        import socket as _socket

        with tempfile.TemporaryDirectory(prefix="sc-prismd-") as td:
            sock_path = os.path.join(td, "prismd.sock")
            store: dict[str, bytes] = {}
            reqs: list[tuple[str, str]] = []
            stop = threading.Event()
            srv = _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM)
            srv.bind(sock_path)
            srv.listen(8)
            srv.settimeout(0.05)

            def serve() -> None:
                while not stop.is_set():
                    try:
                        conn, _ = srv.accept()
                    except _socket.timeout:
                        continue
                    except OSError:
                        break
                    with conn:
                        data = b""
                        while b"\r\n\r\n" not in data:
                            chunk = conn.recv(4096)
                            if not chunk:
                                break
                            data += chunk
                        head, _, rest = data.partition(b"\r\n\r\n")
                        lines = head.decode("ascii", "replace").split("\r\n")
                        method, path = lines[0].split()[:2]
                        clen = 0
                        for ln in lines[1:]:
                            if ln.lower().startswith("content-length:"):
                                clen = int(ln.split(":", 1)[1].strip())
                        while len(rest) < clen:
                            chunk = conn.recv(4096)
                            if not chunk:
                                break
                            rest += chunk
                        reqs.append((method, path))
                        if method == "PUT":
                            store[path] = rest[:clen]
                            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        elif method == "GET" and path in store:
                            body = store[path]
                            conn.sendall(
                                f"HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode("ascii")
                                + body
                            )
                        else:
                            conn.sendall(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")

            th = threading.Thread(target=serve, daemon=True)
            th.start()
            try:
                k = "a" * 64
                self.assertIsNone(mod._cache_get(k, sock_path, None))
                mod._cache_put(k, {"rc": 1, "out": "base-hit"}, sock_path, None)
                got = mod._cache_get(k, sock_path, None)
                self.assertIsNotNone(got)
                self.assertEqual(got["rc"], 1)
                self.assertEqual(got["out"], "base-hit")
                self.assertIn(("PUT", f"/v1/ac/{mod.BASE_CACHE_PRISM_SCOPE}/{k}"), reqs)
                self.assertIn(("GET", f"/v1/ac/{mod.BASE_CACHE_PRISM_SCOPE}/{k}"), reqs)
            finally:
                stop.set()
                srv.close()
                th.join(timeout=2)

    def test_disk_cache_falls_back_to_ci_shared_cache_dir_and_honors_empty_override(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            shared = Path(td) / "shared"
            shared.mkdir()
            job_base = Path(td) / "job-base"
            job_base.mkdir()
            clean = {
                k: v for k, v in os.environ.items()
                if k not in (
                    "CMUX_STATIC_CHECKS_BASE_CACHE_DIR",
                    "CMUX_CI_SHARED_CACHE_DIR",
                    "CI_SHARED_CACHE_DIR",
                    "NEW_RED_ONLY_BASE_CACHE",
                )
            }
            with mock.patch.dict(os.environ, {**clean, "CI_SHARED_CACHE_DIR": str(shared)}, clear=True):
                self.assertEqual(mod._resolve_disk_cache_dir(), shared / "static-checks-base-cache")
            with mock.patch.dict(os.environ, {**clean, "CMUX_CI_SHARED_CACHE_DIR": "", "CI_SHARED_CACHE_DIR": str(shared)}, clear=True):
                self.assertIsNone(mod._resolve_disk_cache_dir())
            # L3 fallback to NEW_RED_ONLY_BASE_CACHE when shared cache dirs are unset.
            with mock.patch.dict(os.environ, {**clean, "NEW_RED_ONLY_BASE_CACHE": str(job_base)}, clear=True):
                self.assertEqual(mod._resolve_disk_cache_dir(), job_base / "static-checks-base-cache")
            # Rule #0: explicit empty CMUX_CI_SHARED_CACHE_DIR still disables disk cache even if NEW_RED_ONLY_BASE_CACHE is set.
            with mock.patch.dict(os.environ, {**clean, "CMUX_CI_SHARED_CACHE_DIR": "", "NEW_RED_ONLY_BASE_CACHE": str(job_base)}, clear=True):
                self.assertIsNone(mod._resolve_disk_cache_dir())
            # Fail-closed: symlinked NEW_RED_ONLY_BASE_CACHE is refused.
            sym = Path(td) / "job-base-link"
            sym.symlink_to(job_base)
            with mock.patch.dict(os.environ, {**clean, "NEW_RED_ONLY_BASE_CACHE": str(sym)}, clear=True):
                self.assertIsNone(mod._resolve_disk_cache_dir())

    def test_fast_export_hardlinks_unchanged_and_isolates_changed_dirty_overlay_and_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            (root / "scripts/ci").mkdir(parents=True)
            (root / "src").mkdir()
            git(root, "init", "-q", "--template=")
            (root / "src/unchanged.txt").write_text("same-content\n", encoding="utf-8")
            (root / "src/changed.txt").write_text("base-v1\n", encoding="utf-8")
            (root / "src/dirty.txt").write_text("base-clean\n", encoding="utf-8")
            (root / "scripts/ci/g.py").write_text("# committed\n", encoding="utf-8")
            (root / "src/link.txt").symlink_to("unchanged.txt")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "base")
            base_sha = git(root, "rev-parse", "HEAD").strip()

            (root / "src/changed.txt").write_text("head-v2\n", encoding="utf-8")
            git(root, "commit", "-q", "-am", "head")
            # Uncommitted edits: dirty non-overlay must NOT leak to base; overlay edit MUST copy without mutating repo.
            (root / "src/dirty.txt").write_text("uncommitted-scratch\n", encoding="utf-8")
            (root / "scripts/ci/g.py").write_text("# overlay\n", encoding="utf-8")

            into = Path(td) / "base-fast"
            into.mkdir()
            mod.export(root, base_sha, into)
            self.assertEqual((into / "src/unchanged.txt").read_text(), "same-content\n")
            self.assertEqual(os.stat(into / "src/unchanged.txt").st_ino, os.stat(root / "src/unchanged.txt").st_ino)
            self.assertEqual((into / "src/changed.txt").read_text(), "base-v1\n")
            self.assertNotEqual(os.stat(into / "src/changed.txt").st_ino, os.stat(root / "src/changed.txt").st_ino)
            self.assertEqual((into / "src/dirty.txt").read_text(), "base-clean\n")
            self.assertEqual((into / "scripts/ci/g.py").read_text(), "# overlay\n")
            self.assertNotEqual(os.stat(into / "scripts/ci/g.py").st_ino, os.stat(root / "scripts/ci/g.py").st_ino)
            self.assertTrue((into / "src/link.txt").is_symlink())
            self.assertEqual(os.readlink(into / "src/link.txt"), "unchanged.txt")

            # Kill switch CMUX_STATIC_CHECKS_FAST_EXPORT=0 falls back to full git archive (distinct inode).
            into_slow = Path(td) / "base-slow"
            into_slow.mkdir()
            with mock.patch.dict(os.environ, {"CMUX_STATIC_CHECKS_FAST_EXPORT": "0"}, clear=False):
                mod.export(root, base_sha, into_slow)
            self.assertEqual((into_slow / "src/unchanged.txt").read_text(), "same-content\n")
            self.assertNotEqual(os.stat(into_slow / "src/unchanged.txt").st_ino, os.stat(root / "src/unchanged.txt").st_ino)

    def test_green_merge_aborts_speculative_export_without_blocking(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            self._make_repo(root)
            changed = Path(td) / "changed.txt"
            changed.write_text("x/f.txt\n", encoding="utf-8")
            guards = [("fast green", ["/bin/sh", "-c", "printf 'ok\n'"], ("x/",))]
            saw_abort = threading.Event()

            def blocking_archive(repo, rev, into, paths=None, abort_event=None):
                if abort_event is not None and abort_event.wait(timeout=5.0):
                    saw_abort.set()
                    return False
                return True

            env_patch = {
                "CMUX_STATIC_CHECKS_BASE_CACHE": "0",
                "CMUX_STATIC_CHECKS_FAST_EXPORT": "0",
                "PRISM_DAEMON_SOCKET": "",
            }
            t0 = time.monotonic()
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.object(mod, "_stream_archive", side_effect=blocking_archive), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                with contextlib.redirect_stdout(io.StringIO()):
                    rc = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
            elapsed = time.monotonic() - t0
            self.assertEqual(rc, 0)
            self.assertTrue(saw_abort.is_set(), "green merge must signal abort_event to speculative export")
            self.assertLess(elapsed, 2.0, f"green merge blocked on speculative export ({elapsed:.2f}s)")


    def test_different_base_sha_with_unchanged_guard_inputs_hits_tree_cache_and_skips_export(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            cache_dir = Path(td) / "cache"
            self._make_repo(root)
            base1 = git(root, "rev-parse", "HEAD^1").strip()
            # Advance base with a commit touching an unrelated directory (outside guard input "x/").
            (root / "unrelated").mkdir()
            (root / "unrelated/note.txt").write_text("move base\n", encoding="utf-8")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "base2-unrelated")
            base2 = git(root, "rev-parse", "HEAD").strip()
            (root / "x/other.txt").write_text("pr edit\n", encoding="utf-8")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "head2")
            changed = Path(td) / "changed.txt"
            changed.write_text("x/other.txt\n", encoding="utf-8")
            guards = [
                ("debt guard", ["/bin/sh", "-c", "printf '%s/x/f.txt:1: base debt\n' '{root}'; exit 1"], ("x/",)),
            ]
            orig_export = mod.export
            export_calls = 0

            def counting_export(repo, rev, into):
                nonlocal export_calls
                export_calls += 1
                return orig_export(repo, rev, into)

            env_patch = {
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_STATIC_CHECKS_BASE_CACHE_DIR": str(cache_dir),
                "PRISM_DAEMON_SOCKET": str(Path(td) / "no-prismd.sock"),
                "CMUX_PRISMD_SOCKET": str(Path(td) / "no-prismd.sock"),
            }
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.object(mod, "export", side_effect=counting_export), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                out1 = io.StringIO()
                with contextlib.redirect_stdout(out1):
                    rc1 = mod.main(["--repo", str(root), "--base", base1, "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc1, 0, out1.getvalue())
                self.assertEqual(export_calls, 1)

                # Different base SHA (base2 != base1), identical x/ subtree -> per-guard tree cache HIT, 0 exports!
                out2 = io.StringIO()
                with contextlib.redirect_stdout(out2):
                    rc2 = mod.main(["--repo", str(root), "--base", base2, "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc2, 0, out2.getvalue())
                self.assertEqual(export_calls, 1, "unchanged guard input tree on newer base SHA must skip export")
                self.assertIn("fail (base debt)", out2.getvalue())

                # Base commit that DOES modify x/ invalidates the tree cache fail-closed!
                (root / "x/f.txt").write_text("debt-line-2\n", encoding="utf-8")
                git(root, "add", "-A")
                git(root, "commit", "-q", "-m", "base3-touches-x")
                base3 = git(root, "rev-parse", "HEAD").strip()
                out3 = io.StringIO()
                with contextlib.redirect_stdout(out3):
                    rc3 = mod.main(["--repo", str(root), "--base", base3, "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc3, 0, out3.getvalue())
                self.assertEqual(export_calls, 2, "edit inside guard input prefix must miss tree cache")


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
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_FAST_GATE_STATIC_CHECKS_BASE_CACHE_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return False
    loader = unittest.defaultTestLoader
    items: list[tuple[str, str]] = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return False
    t0 = _time.monotonic()
    setUpModule()
    try:
        ctx = mp.get_context("fork")
        with ctx.Pool(processes=workers) as pool:
            rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    finally:
        tearDownModule()
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    return True


class _FakePrismdStaticChecksServer:
    """Threaded AF_UNIX HTTP server speaking /v1/ac/has and /v1/ac/<scope>/<digest>."""

    def __init__(self, sock_path: str) -> None:
        import http.server
        import json as _json
        import socketserver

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
                body = _json.loads(self.rfile.read(length).decode("utf-8"))
                keys = body.get("keys", [])
                parent.has_calls.append(list(keys))
                present = [k for k in keys if k in parent.store]
                out = _json.dumps({"present": present}).encode("utf-8")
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
        self._thread = threading.Thread(target=self._srv.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=2)


class StaticChecksHeadPrismCacheTests(unittest.TestCase):
    def _make_two_dir_repo(self, root: Path) -> None:
        shutil.copytree(_ensure_sc_tpl() / "two-dir", root)

    def test_head_guards_cold_warm_cross_commit_and_history_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sc-head-") as td:
            root = Path(td) / "repo"
            self._make_two_dir_repo(root)
            counter = Path(td) / "runs.log"
            changed = Path(td) / "changed.txt"
            changed.write_text("x/a.txt\ny/b.txt\n", encoding="utf-8")
            srv = _FakePrismdStaticChecksServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)

            def _py_guard(tag: str) -> list[str]:
                return ["/bin/sh", "-c", f"printf '%s\n' {shlex.quote(tag)} >> {shlex.quote(str(counter))}; printf 'ok-%s\n' {shlex.quote(tag)}"]

            guards = [
                ("alpha guard", _py_guard("alpha"), ("x/",)),
                ("beta guard", _py_guard("beta"), ("y/",)),
                (mod.COPY_GUARD, _py_guard("copy"), ("x/",)),
            ]
            env_patch = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_STATIC_CHECKS_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_CI_SHARED_CACHE_DIR": "",
            }
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                # 1. Cold run: all 3 execute; only alpha & beta stored under static-checks-head (COPY_GUARD fails closed).
                out1 = io.StringIO()
                with contextlib.redirect_stdout(out1):
                    rc1 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc1, 0, out1.getvalue())
                self.assertEqual(sorted(counter.read_text().splitlines()), ["alpha", "beta", "copy"])
                head_puts = [(k, ttl) for k, ttl in srv.put_calls if k.startswith("static-checks-head/")]
                self.assertEqual(len(head_puts), 2)
                self.assertTrue(all(ttl == "604800" for _, ttl in head_puts))
                self.assertTrue(any(
                    all(k.startswith("static-checks-head/") for k in batch) and len(batch) == 2
                    for batch in srv.has_calls
                ))
                self.assertNotIn("cached (prismd)", out1.getvalue())

                # 2. Warm run: alpha & beta hit cache (0 re-runs), COPY_GUARD still runs live.
                counter.write_text("")
                out2 = io.StringIO()
                with contextlib.redirect_stdout(out2):
                    rc2 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc2, 0, out2.getvalue())
                self.assertEqual(counter.read_text().splitlines(), ["copy"])
                self.assertIn("static checks: 2/3 merge guard(s) cached (prismd)", out2.getvalue())

            # 3. All-green cached fast path: 0 executions AND 0 base exports!
            pure_guards = guards[:2]
            counter.write_text("")
            with mock.patch.object(mod, "GUARDS", pure_guards), \
                    mock.patch.object(mod, "export", side_effect=AssertionError("must not export")), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                out3 = io.StringIO()
                with contextlib.redirect_stdout(out3):
                    rc3 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc3, 0, out3.getvalue())
                self.assertEqual(counter.read_text().splitlines(), [])
                self.assertIn("static checks: 2/2 merge guard(s) cached (prismd)", out3.getvalue())

            # 4. Cross-commit edit to y/b.txt: alpha STAYS cached, only beta re-runs!
            (root / "y/b.txt").write_text("beta-v2\n", encoding="utf-8")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "edit y only")
            counter.write_text("")
            with mock.patch.object(mod, "GUARDS", pure_guards), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                out4 = io.StringIO()
                with contextlib.redirect_stdout(out4):
                    rc4 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc4, 0, out4.getvalue())
                self.assertEqual(counter.read_text().splitlines(), ["beta"])
                self.assertIn("static checks: 1/2 merge guard(s) cached (prismd)", out4.getvalue())

    def test_head_red_base_debt_cached_and_skips_both_runs_and_export(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sc-debt-") as td:
            root = Path(td) / "repo"
            self._make_two_dir_repo(root)
            counter = Path(td) / "runs.log"
            changed = Path(td) / "changed.txt"
            changed.write_text("x/a.txt\n", encoding="utf-8")
            srv = _FakePrismdStaticChecksServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)

            guards = [("debt guard", ["/bin/sh", "-c", f"printf 'ran\n' >> {shlex.quote(str(counter))}; printf '%s/x/a.txt:1: pre-existing debt\n' '{{root}}'; exit 1"], ("x/",))]
            env_patch = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_STATIC_CHECKS_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_CI_SHARED_CACHE_DIR": "",
            }
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                out1 = io.StringIO()
                with contextlib.redirect_stdout(out1):
                    rc1 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc1, 0, out1.getvalue())
                self.assertIn("fail (base debt)", out1.getvalue())

                # Second run: both HEAD and BASE hit prismd -> 0 guard runs, 0 exports, identical base-debt verdict!
                counter.write_text("")
                out2 = io.StringIO()
                with mock.patch.object(mod, "export", side_effect=AssertionError("must not export")), \
                        contextlib.redirect_stdout(out2):
                    rc2 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc2, 0, out2.getvalue())
                self.assertEqual(counter.read_text().splitlines(), [])
                self.assertIn("static checks: 1/1 merge guard(s) cached (prismd)", out2.getvalue())
                self.assertIn("fail (base debt)", out2.getvalue())

    def test_head_cache_opt_outs_rule0_and_dirty_tree_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sc-opt-") as td:
            root = Path(td) / "repo"
            self._make_two_dir_repo(root)
            counter = Path(td) / "runs.log"
            changed = Path(td) / "changed.txt"
            changed.write_text("x/a.txt\n", encoding="utf-8")
            srv = _FakePrismdStaticChecksServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)

            guards = [
                ("alpha guard", ["/bin/sh", "-c", f"printf 'ran\n' >> {shlex.quote(str(counter))}; printf 'ok\n'"], ("x/",)),
            ]
            base_env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_STATIC_CHECKS_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_CI_SHARED_CACHE_DIR": "",
            }
            # Seed cache first.
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, base_env, clear=False), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)]), 0)
            self.assertTrue(any(k.startswith("static-checks-head/") for k in srv.store))

            # Rule #0: PRISM_DAEMON_SOCKET="" must return None even if CMUX_PRISMD_SOCKET is set.
            self.assertIsNone(mod._resolve_prismd_socket({"PRISM_DAEMON_SOCKET": "", "CMUX_PRISMD_SOCKET": srv.sock_path}))

            opt_outs = [
                ({}, ["--no-prism-cache"]),
                ({"CMUX_PRISMD_DISABLE": "1"}, []),
                ({"PRISM_DAEMON_SOCKET": ""}, []),
                ({"CMUX_STATIC_CHECKS_NO_PRISM_CACHE": "1"}, []),
                ({"CMUX_NEW_RED_ONLY_RECHECK_PATHS": "x/a.txt"}, []),
            ]
            for extra_env, extra_args in opt_outs:
                counter.write_text("")
                has_before = len(srv.has_calls)
                out = io.StringIO()
                with mock.patch.object(mod, "GUARDS", guards), \
                        mock.patch.dict(os.environ, {**base_env, **extra_env}, clear=False), \
                        contextlib.redirect_stdout(out):
                    rc = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed), *extra_args])
                self.assertEqual(rc, 0, out.getvalue())
                self.assertEqual(counter.read_text().splitlines(), ["ran"])
                self.assertEqual(len(srv.has_calls), has_before)
                self.assertNotIn("cached (prismd)", out.getvalue())

            # Dirty working tree outside OVERLAY_ROOTS fails closed for HEAD cache.
            (root / "x/a.txt").write_text("alpha-dirty\n", encoding="utf-8")
            counter.write_text("")
            out_d = io.StringIO()
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, base_env, clear=False), \
                    contextlib.redirect_stdout(out_d):
                rc_d = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
            self.assertEqual(rc_d, 0, out_d.getvalue())
            self.assertEqual(counter.read_text().splitlines(), ["ran"])
            self.assertNotIn("cached (prismd)", out_d.getvalue())

    def test_head_cache_allows_ci_stable_overlay_and_invalidates_on_overlay_change(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sc-ov-") as td:
            root = Path(td) / "repo"
            (root / "scripts/ci").mkdir(parents=True)
            (root / "tests").mkdir(parents=True)
            (root / "x").mkdir(parents=True)
            git(root, "init", "-q", "--template=")
            (root / "x/a.txt").write_text("base\n", encoding="utf-8")
            (root / "scripts/ci/overlaid.py").write_text("v1\n", encoding="utf-8")
            (root / "tests/test_ov.py").write_text("t1\n", encoding="utf-8")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "base")
            (root / "x/a.txt").write_text("head\n", encoding="utf-8")
            git(root, "commit", "-q", "-am", "head")

            changed = Path(td) / "changed.txt"
            changed.write_text("x/a.txt\n", encoding="utf-8")
            counter = Path(td) / "runs.log"
            guards = [("Alpha guard", ["/bin/sh", "-c", f"printf 'ran\n' >> {shlex.quote(str(counter))}"], ("x/",))]

            srv = _FakePrismdStaticChecksServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            base_env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_STATIC_CHECKS_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_CI_SHARED_CACHE_DIR": "",
            }

            # Simulate ci-stable overlay modifying scripts/ci/overlaid.py and adding tests/new_ov.py.
            (root / "scripts/ci/overlaid.py").write_text("v2-overlay\n", encoding="utf-8")
            (root / "tests/new_ov.py").write_text("extra\n", encoding="utf-8")
            self.assertTrue(mod._head_repo_is_clean(root))

            # 1. Cold run under overlay populates prismd HEAD cache.
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, base_env, clear=False), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)]), 0)
            self.assertEqual(counter.read_text().splitlines(), ["ran"])

            # 2. Warm run with the same ci-stable overlay hits prismd HEAD cache!
            counter.write_text("")
            out_w = io.StringIO()
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, base_env, clear=False), \
                    contextlib.redirect_stdout(out_w):
                self.assertEqual(mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)]), 0)
            self.assertEqual(counter.read_text().splitlines(), [])
            self.assertIn("static checks: 1/1 merge guard(s) cached (prismd)", out_w.getvalue())

            # 3. Updating or deleting an overlay file changes _overlay_digest and misses cleanly.
            (root / "scripts/ci/overlaid.py").write_text("v3-overlay\n", encoding="utf-8")
            counter.write_text("")
            out_m = io.StringIO()
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, base_env, clear=False), \
                    contextlib.redirect_stdout(out_m):
                self.assertEqual(mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)]), 0)
            self.assertEqual(counter.read_text().splitlines(), ["ran"])
            self.assertNotIn("cached (prismd)", out_m.getvalue())

            (root / "tests/test_ov.py").unlink()
            counter.write_text("")
            out_del = io.StringIO()
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, base_env, clear=False), \
                    contextlib.redirect_stdout(out_del):
                self.assertEqual(mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)]), 0)
            self.assertEqual(counter.read_text().splitlines(), ["ran"])
            self.assertNotIn("cached (prismd)", out_del.getvalue())

            # 4. Symlink under OVERLAY_ROOTS fails closed (_overlay_digest returns "").
            (root / "scripts/ci/link.py").symlink_to("overlaid.py")
            self.assertEqual(mod._overlay_digest(root), "")

    def test_sparse_checkout_caches_unaffected_tier_a_and_fails_closed_on_omitted_and_whole_tree(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sc-sp-") as td:
            root = Path(td) / "repo"
            (root / "scripts/ci").mkdir(parents=True)
            (root / "tests").mkdir()
            (root / "x").mkdir()
            (root / "y").mkdir()
            (root / "heavy").mkdir()
            git(root, "init", "-q", "--template=")
            (root / "x/a.txt").write_text("alpha\n", encoding="utf-8")
            (root / "y/b.txt").write_text("beta\n", encoding="utf-8")
            (root / "heavy/omit.txt").write_text("big\n", encoding="utf-8")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "base")
            git(root, "commit", "-q", "--allow-empty", "-m", "head")

            # Mark y/b.txt and heavy/omit.txt as sparse-omitted (skip-worktree + off disk).
            git(root, "update-index", "--skip-worktree", "y/b.txt", "heavy/omit.txt")
            (root / "y/b.txt").unlink()
            (root / "heavy/omit.txt").unlink()

            counter = Path(td) / "runs.log"
            changed = Path(td) / "changed.txt"
            changed.write_text("x/a.txt\ny/b.txt\n", encoding="utf-8")
            srv = _FakePrismdStaticChecksServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)

            def _py_guard(tag: str) -> list[str]:
                return ["/bin/sh", "-c", f"printf '%s\n' {shlex.quote(tag)} >> {shlex.quote(str(counter))}; printf 'ok-%s\n' {shlex.quote(tag)}"]

            guards = [
                ("alpha guard", _py_guard("alpha"), ("x/",)),
                ("beta guard", _py_guard("beta"), ("y/",)),
                (mod.FLEET_RULE_GUARD, _py_guard("fleet"), ("",)),
            ]
            env_patch = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_STATIC_CHECKS_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_CI_SHARED_CACHE_DIR": "",
            }
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                with contextlib.redirect_stdout(io.StringIO()):
                    rc1 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc1, 0)
                self.assertEqual(sorted(counter.read_text().splitlines()), ["alpha", "beta", "fleet"])

                # Warm run on sparse checkout: ONLY alpha (unaffected Tier A) hits prismd; beta (overlaps y/)
                # and fleet (Tier B whole-tree) fail closed and re-run.
                counter.write_text("")
                out2 = io.StringIO()
                with contextlib.redirect_stdout(out2):
                    rc2 = mod.main(["--repo", str(root), "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                self.assertEqual(rc2, 0, out2.getvalue())
                self.assertEqual(sorted(counter.read_text().splitlines()), ["beta", "fleet"])
                self.assertIn("static checks: 1/3 merge guard(s) cached (prismd)", out2.getvalue())

    def test_collapse_archive_pathspecs_and_fast_export_with_sparse_dir(self) -> None:
        # Pure unit check of directory collapsing.
        need = ["omit/a/1.txt", "omit/a/2.txt", "omit/b/3.txt", "mixed/changed.txt", "root.txt"]
        preserved = ["keep/x.txt", "mixed/unchanged.txt"]
        self.assertEqual(
            mod._collapse_archive_pathspecs(need, preserved),
            ["mixed/changed.txt", "omit", "root.txt"],
        )

        # End-to-end sparse fast export: hardlinks present files and streams collapsed omitted dir.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            (root / "keep").mkdir(parents=True)
            (root / "omit/sub").mkdir(parents=True)
            git(root, "init", "-q", "--template=")
            (root / "keep/a.txt").write_text("present\n", encoding="utf-8")
            (root / "keep/b.txt").write_text("present-b\n", encoding="utf-8")
            (root / "omit/sub/one.txt").write_text("omitted-1\n", encoding="utf-8")
            (root / "omit/sub/two.txt").write_text("omitted-2\n", encoding="utf-8")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "base")
            base_sha = git(root, "rev-parse", "HEAD").strip()
            git(root, "update-index", "--skip-worktree", "omit/sub/one.txt", "omit/sub/two.txt")
            (root / "omit/sub/one.txt").unlink()
            (root / "omit/sub/two.txt").unlink()

            seen_paths: list[list[str] | None] = []
            real_stream = mod._stream_archive

            def spy_stream(repo, rev, into, paths=None, abort_event=None):
                seen_paths.append(list(paths) if paths is not None else None)
                return real_stream(repo, rev, into, paths, abort_event)

            into = Path(td) / "out"
            into.mkdir()
            with mock.patch.object(mod, "_stream_archive", side_effect=spy_stream):
                mod.export(root, base_sha, into)
            self.assertEqual(seen_paths, [["omit"]])
            self.assertEqual(os.stat(into / "keep/a.txt").st_ino, os.stat(root / "keep/a.txt").st_ino)
            self.assertEqual((into / "omit/sub/one.txt").read_text(), "omitted-1\n")
            self.assertEqual((into / "omit/sub/two.txt").read_text(), "omitted-2\n")

    def test_cached_red_aborts_speculative_export_without_blocking(self) -> None:
        """When a cold base_sha still hits tree_guard_keys for every merge red, abort speculative export."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            cache_dir = Path(td) / "cache"
            self._make_two_dir_repo(root)
            base1 = git(root, "rev-parse", "HEAD^1").strip()
            # Advance base touching unrelated dir y/; debt guard watches x/ only, while whole-tree guard passes.
            (root / "y/b.txt").write_text("beta-v2\n", encoding="utf-8")
            git(root, "commit", "-q", "-am", "base2")
            base2 = git(root, "rev-parse", "HEAD").strip()
            (root / "x/a.txt").write_text("alpha-v1\n", encoding="utf-8")
            git(root, "commit", "-q", "--allow-empty", "-m", "head2")
            changed = Path(td) / "changed.txt"
            changed.write_text("x/a.txt\n", encoding="utf-8")
            guards = [
                ("debt guard", ["/bin/sh", "-c", "printf '%s/x/a.txt:1: debt\n' '{root}'; exit 1"], ("x/",)),
                (mod.FLEET_RULE_GUARD, ["/bin/sh", "-c", "printf 'ok\n'"], ("",)),
            ]
            env_patch = {
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_STATIC_CHECKS_BASE_CACHE_DIR": str(cache_dir),
                "PRISM_DAEMON_SOCKET": "",
                "CMUX_PRISMD_SOCKET": "",
            }
            # 1. Seed tree cache for debt guard on base1.
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, env_patch, clear=False), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(mod.main(["--repo", str(root), "--base", base1, "--head", "HEAD", "--changed", str(changed)]), 0)

            # 2. On base2 (new base_sha, FLEET_RULE_GUARD has no tree key so base_seen is False,
            #    but debt guard IS in cached_base and FLEET_RULE_GUARD passes on merge):
            #    speculative export must receive abort_event immediately!
            saw_abort = threading.Event()

            def blocking_export(repo, rev, into):
                ev = getattr(mod._EXPORT_TLS, "abort_event", None)
                if ev is not None and ev.wait(timeout=5.0):
                    saw_abort.set()

            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.object(mod, "export", side_effect=blocking_export), \
                    mock.patch.dict(os.environ, env_patch, clear=False):
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    rc = mod.main(["--repo", str(root), "--base", base2, "--head", "HEAD", "--changed", str(changed)])
            self.assertEqual(rc, 0, out.getvalue())
            self.assertTrue(saw_abort.is_set(), "all-cached reds must abort speculative export")
            self.assertIn("fail (base debt)", out.getvalue())

    def test_fast_export_overlaps_give_history_and_honors_abort_event(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            self._make_two_dir_repo(root)
            base_sha = git(root, "rev-parse", "HEAD^1").strip()
            # 1. Overlapping give_history runs inside _try_fast_export, passes maintenance.auto=false, and creates valid git tree.
            recorded_git_cmds: list[tuple[str, ...]] = []
            real_git = mod.git

            def spy_git(r, *args):
                recorded_git_cmds.append(tuple(args))
                return real_git(r, *args)

            into = Path(td) / "out"
            into.mkdir()
            with mock.patch.object(mod, "git", side_effect=spy_git):
                mod.export(root, base_sha, into)
            self.assertEqual(
                git(into, "rev-parse", "HEAD^{tree}").strip(),
                git(root, "rev-parse", f"{base_sha}^{{tree}}").strip(),
            )
            self.assertTrue(git(into, "rev-parse", "HEAD^1").strip())
            self.assertTrue(git(into, "ls-files").strip())
            init_cmds = [c for c in recorded_git_cmds if "init" in c]
            self.assertTrue(init_cmds and "maintenance.auto=false" in init_cmds[0])

            # 2. Pre-set abort_event short-circuits give_history without spawning git init.
            into2 = Path(td) / "aborted"
            into2.mkdir()
            ev = threading.Event()
            ev.set()
            mod.give_history(root, base_sha, into2, abort_event=ev)
            self.assertFalse((into2 / ".git").exists())

    def test_non_overlay_guards_ignore_unrelated_ci_overlay_churn_while_overlay_guards_stay_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sc-nonov-") as td:
            root = Path(td) / "repo"
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/cmux-next").mkdir(parents=True)
            (root / "Packages/macOS/CmuxNext").mkdir(parents=True)
            (root / "tests").mkdir(parents=True)
            git(root, "init", "-q", "--template=")
            (root / "Packages/macOS/CmuxNext/a.swift").write_text("let a = 1\n", encoding="utf-8")
            (root / "scripts/cmux-next/check-retry-prompts.py").write_text("print('ok')\n", encoding="utf-8")
            (root / "scripts/ci/unrelated.py").write_text("v1\n", encoding="utf-8")
            (root / "tests/test_unrelated.py").write_text("t1\n", encoding="utf-8")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "base")
            base_sha = git(root, "rev-parse", "HEAD").strip()
            (root / "Packages/macOS/CmuxNext/a.swift").write_text("let a = 2\n", encoding="utf-8")
            git(root, "commit", "-q", "-am", "head")

            changed = Path(td) / "changed.txt"
            changed.write_text("Packages/macOS/CmuxNext/a.swift\n", encoding="utf-8")
            counter = Path(td) / "runs.log"
            guards = [(
                "Retry prompts",
                ["/bin/sh", "-c", f"printf 'ran\n' >> {shlex.quote(str(counter))}"],
                ("Packages/macOS/CmuxNext/", "scripts/cmux-next/check-retry-prompts"),
            )]

            srv = _FakePrismdStaticChecksServer(os.path.join(td, "p.sock"))
            self.addCleanup(srv.close)
            base_env = {
                "PRISM_DAEMON_SOCKET": srv.sock_path,
                "CMUX_PRISMD_DISABLE": "",
                "CMUX_PRISM_DAEMON": "",
                "CMUX_STATIC_CHECKS_NO_PRISM_CACHE": "",
                "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
                "CMUX_STATIC_CHECKS_BASE_CACHE": "1",
                "CMUX_CI_SHARED_CACHE_DIR": "",
            }
            (root / "scripts/ci/unrelated.py").write_text("ci-stable-v1\n", encoding="utf-8")
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, base_env, clear=False), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(mod.main(["--repo", str(root), "--base", base_sha, "--head", "HEAD", "--changed", str(changed)]), 0)
            self.assertEqual(counter.read_text().splitlines(), ["ran"])

            # Unrelated CI_INFRA_SHA overlay bump must NOT invalidate Retry prompts HEAD cache.
            (root / "scripts/ci/unrelated.py").write_text("ci-stable-v2\n", encoding="utf-8")
            (root / "tests/test_unrelated.py").write_text("t2\n", encoding="utf-8")
            counter.write_text("")
            out_hit = io.StringIO()
            with mock.patch.object(mod, "GUARDS", guards), \
                    mock.patch.dict(os.environ, base_env, clear=False), \
                    contextlib.redirect_stdout(out_hit):
                self.assertEqual(mod.main(["--repo", str(root), "--base", base_sha, "--head", "HEAD", "--changed", str(changed)]), 0)
            self.assertEqual(counter.read_text().splitlines(), [])
            self.assertIn("static checks: 1/1 merge guard(s) cached (prismd)", out_hit.getvalue())

            # Fail-closed check: overlay-touching and unknown guards still bind the full overlay digest.
            self.assertEqual(
                mod._guard_overlay_token("Retry prompts", ["python3", "scripts/cmux-next/check-retry-prompts.py"], ("Packages/",), "ov-full"),
                mod._self_script_digest(),
            )
            self.assertEqual(
                mod._guard_overlay_token("No literal state roots (per-build isolation S7, cx-is1kf.8)", ["bash", "scripts/cmux-next/check-state-roots.sh"], ("scripts/",), "ov-full"),
                "ov-full",
            )
            self.assertEqual(
                mod._guard_overlay_token(mod.FLEET_RULE_GUARD, ["python3", "tests/test_ci_fleet_rule_lints.py"], ("",), "ov-full"),
                "ov-full",
            )
            self.assertEqual(
                mod._guard_overlay_token("Custom guard", ["/bin/sh", "-c", "true"], ("Packages/",), "ov-full"),
                "ov-full",
            )

    def test_prefix_scoped_export_and_leaf_dirs_and_single_overlay_snapshot(self) -> None:
        self.assertEqual(
            mod._leaf_dirs({"/a", "/a/b", "/a/b/c", "/a/d"}),
            ["/a/b/c", "/a/d"],
        )
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="sc-pref-") as td:
            root = Path(td) / "repo"
            (root / "Packages/macOS/CmuxNext").mkdir(parents=True)
            (root / "vendor/huge").mkdir(parents=True)
            (root / "scripts/ci").mkdir(parents=True)
            git(root, "init", "-q", "--template=")
            (root / "Packages/macOS/CmuxNext/a.swift").write_text("base\n", encoding="utf-8")
            (root / "vendor/huge/blob.txt").write_text("unused\n", encoding="utf-8")
            (root / "scripts/ci/ov.py").write_text("committed\n", encoding="utf-8")
            git(root, "add", "-A")
            git(root, "commit", "-q", "-m", "base")
            base_sha = git(root, "rev-parse", "HEAD").strip()
            (root / "Packages/macOS/CmuxNext/a.swift").write_text("head\n", encoding="utf-8")
            git(root, "commit", "-q", "-am", "head")
            (root / "scripts/ci/ov.py").write_text("overlaid\n", encoding="utf-8")

            snap = mod._overlay_snapshot(root)
            self.assertIsNotNone(snap)
            assert snap is not None
            ov_dig, ov_rels = snap
            self.assertEqual(ov_dig, mod._overlay_digest(root))
            self.assertEqual(ov_rels, ["scripts/ci/ov.py"])

            into = Path(td) / "out"
            into.mkdir()
            mod.export(root, base_sha, into, overlay_rels=ov_rels, only_pathspecs=("Packages/macOS/CmuxNext", "scripts/ci", "tests", "scripts"))
            self.assertEqual((into / "Packages/macOS/CmuxNext/a.swift").read_text(), "base\n")
            self.assertEqual((into / "scripts/ci/ov.py").read_text(), "overlaid\n")
            self.assertFalse((into / "vendor/huge/blob.txt").exists())
            mod._fast_rmtree(into)
            self.assertEqual(list(into.iterdir()), [])


if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
