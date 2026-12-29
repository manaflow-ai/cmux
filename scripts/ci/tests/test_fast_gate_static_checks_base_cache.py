#!/usr/bin/env python3
"""Hermetic tests for fast_gate_static_checks.py base-verdict cache (disk + prismd) and green-merge skip."""

from __future__ import annotations

import contextlib
import io
import os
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


def git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args],
        check=True, capture_output=True, text=True, env=_git_iso_env(),
    ).stdout


class StaticChecksBaseCacheTests(unittest.TestCase):
    def _make_repo(self, root: Path) -> None:
        (root / "scripts/ci").mkdir(parents=True)
        (root / "tests").mkdir()
        (root / "x").mkdir()
        git(root, "init", "-q")
        (root / "x/f.txt").write_text("debt-line\n", encoding="utf-8")
        git(root, "add", "-A")
        git(root, "commit", "-q", "-m", "parent")
        (root / "x/f.txt").write_text("debt-line\n", encoding="utf-8")
        git(root, "commit", "-q", "--allow-empty", "-m", "base")
        (root / "x/f.txt").write_text("debt-line\n", encoding="utf-8")
        git(root, "commit", "-q", "--allow-empty", "-m", "head")

    def test_second_run_on_same_base_hits_cache_and_skips_export(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td) / "repo"
            cache_dir = Path(td) / "cache"
            self._make_repo(root)
            changed = Path(td) / "changed.txt"
            changed.write_text("x/f.txt\n", encoding="utf-8")
            guards = [
                ("debt guard", ["python3", "-c", "import sys; print('{root}/x/f.txt:1: base debt'); sys.exit(1)"], ("x/",)),
                ("green guard", ["python3", "-c", "print('ok')"], ("x/",)),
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
                ("debt guard", ["python3", "-c", "import sys; print(open('{root}/x/f.txt').read()); sys.exit(1)"], ("x/",)),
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
                    ["python3", "-c", f"import pathlib; p = pathlib.Path('{marker}'); "
                     f"('{root}' == '{{root}}') or p.write_text('ran')"],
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
            git(root, "init", "-q")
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
            guards = [("fast green", ["python3", "-c", "print('ok')"], ("x/",))]
            saw_abort = threading.Event()

            def blocking_archive(repo, rev, into, paths=None, abort_event=None):
                if abort_event is not None and abort_event.wait(timeout=5.0):
                    saw_abort.set()
                    return False
                return True

            env_patch = {"CMUX_STATIC_CHECKS_BASE_CACHE": "0", "CMUX_STATIC_CHECKS_FAST_EXPORT": "0"}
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
                ("debt guard", ["python3", "-c", "import sys; print('{root}/x/f.txt:1: base debt'); sys.exit(1)"], ("x/",)),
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


def _run_parallel_main() -> None:
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_FAST_GATE_STATIC_CHECKS_BASE_CACHE_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        unittest.main()
        return
    loader = unittest.defaultTestLoader
    items: list[tuple[str, str]] = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        unittest.main()
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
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


if __name__ == "__main__":
    _run_parallel_main()
