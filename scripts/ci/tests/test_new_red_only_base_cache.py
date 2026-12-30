#!/usr/bin/env python3
"""Unit and integration tests for scripts/ci/new_red_only_base_cache.py and new_red_only.sh base-cache wiring."""
from __future__ import annotations

import json
import os
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import new_red_only_base_cache as base_cache  # noqa: E402
import python_tests_reading_changes  # noqa: E402
import multiprocessing

WRAPPER = CI_DIR / "new_red_only.sh"


def _clean_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(("NEW_RED_ONLY_", "CMUX_NEW_RED_ONLY_", "CI_NEW_RED_ONLY_"))
        and k
        not in (
            "CI_STEP_DEADLINE",
            "CMUX_GUARDS_HEAD_SHA",
            "CMUX_CI_SHARED_CACHE_DIR",
            "CMUX_CI_STABLE_ROOT",
            "CMUX_LAND_GATE_WORKTREE",
            "CMUX_LAND_GATE_CI_OVERLAY",
            "GITHUB_ACTIONS",
            "CI_PATHS_FILE",
            "CI_COVERED_PYTHON_TESTS",
            "CMUX_PYTHON_CHANGED_SHARD",
        )
    }
    env.update(
        {
            "GIT_AUTHOR_NAME": "t",
            "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t",
            "GIT_COMMITTER_EMAIL": "t@example.invalid",
            "PRISM_DAEMON_SOCKET": "",
            "CMUX_CI_SHARED_CACHE_DIR": "",
        }
    )
    if extra:
        env.update(extra)
    return env


def _git(cwd: Path, *args: str, env: dict[str, str] | None = None) -> str:
    proc = subprocess.run(
        ["git", *args],
        cwd=cwd,
        check=True,
        capture_output=True,
        text=True,
        env=env or _clean_env(),
    )
    return proc.stdout.strip()


class _MockPrismdServer:
    """In-process AF_UNIX HTTP/1.1 mock for prismd /v1/ac/<scope>/<digest64>."""

    def __init__(
        self,
        sock_path: Path,
        *,
        delay_s: float = 0.0,
        put_status: int = 201,
        block_event: threading.Event | None = None,
    ) -> None:
        self.sock_path = sock_path
        self.delay_s = delay_s
        self.put_status = put_status
        self.block_event = block_event
        self.responded = threading.Event()
        self.store: dict[str, bytes] = {}
        self.requests: list[tuple[str, str, dict[str, str], bytes]] = []
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(str(sock_path))
        self._sock.listen(16)
        self._sock.settimeout(0.1)
        self._thread = threading.Thread(target=self._serve, daemon=True)

    def __enter__(self) -> "_MockPrismdServer":
        self._thread.start()
        return self

    def __exit__(self, *_: object) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2.0)

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(2.0)
            data = b""
            while b"\r\n\r\n" not in data and len(data) < 256 * 1024:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                data += chunk
            head, sep, body = data.partition(b"\r\n\r\n")
            if not sep:
                return
            lines = head.split(b"\r\n")
            req_parts = lines[0].decode("latin1").split(" ", 2)
            method, path = req_parts[0], req_parts[1]
            headers: dict[str, str] = {}
            for ln in lines[1:]:
                if b":" in ln:
                    k, v = ln.split(b":", 1)
                    headers[k.decode("latin1").strip().lower()] = v.decode("latin1").strip()
            clen = int(headers.get("content-length", "0"))
            while len(body) < clen:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                body += chunk
            body = body[:clen]
            self.requests.append((method, path, headers, body))

            if self.block_event is not None:
                self.block_event.wait(timeout=5.0)
            if self.delay_s > 0:
                time.sleep(self.delay_s)
            self.responded.set()

            if method == "GET":
                if path in self.store:
                    payload = self.store[path]
                    resp = (
                        f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                        f"Content-Length: {len(payload)}\r\nConnection: close\r\n\r\n"
                    ).encode("ascii") + payload
                else:
                    msg = b'{"error":"action cache miss"}'
                    resp = (
                        f"HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\n"
                        f"Content-Length: {len(msg)}\r\nConnection: close\r\n\r\n"
                    ).encode("ascii") + msg
            elif method == "PUT":
                if self.put_status in (200, 201, 204):
                    self.store[path] = body
                msg = b'{"ok":true}'
                resp = (
                    f"HTTP/1.1 {self.put_status} Created\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(msg)}\r\nConnection: close\r\n\r\n"
                ).encode("ascii") + msg
            else:
                msg = b'{"error":"method not allowed"}'
                resp = (
                    f"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: {len(msg)}\r\nConnection: close\r\n\r\n"
                ).encode("ascii") + msg
            conn.sendall(resp)
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass


class CacheKeyIsolationTest(unittest.TestCase):
    def _make_repo(self) -> tuple[Path, str, str]:
        tmp = Path(tempfile.mkdtemp(prefix="nro-key."))
        self.addCleanup(shutil.rmtree, tmp, True)
        _git(tmp, "init", "-q")
        (tmp / "tests").mkdir()
        (tmp / "tests/test_a.py").write_text("import unittest\n", encoding="utf-8")
        (tmp / "tests/test_b.py").write_text("import unittest\n", encoding="utf-8")
        (tmp / "tests/test_delta.py").write_text("import guard_delta\n", encoding="utf-8")
        (tmp / "tests/test_wf_size.py").write_text(
            'import os\nrev = "HEAD" if (os.environ.get("CMUX_GUARDS_HEAD_SHA") or "").strip() else "HEAD^1"\n',
            encoding="utf-8",
        )
        (tmp / "tests/test_head_sha.py").write_text(
            'import os\nhead = os.environ["CMUX_GUARDS_HEAD_SHA"]\n',
            encoding="utf-8",
        )
        _git(tmp, "add", "-A")
        _git(tmp, "commit", "-qm", "base")
        base_sha = _git(tmp, "rev-parse", "HEAD")
        (tmp / "changed.txt").write_text("pr1\n", encoding="utf-8")
        _git(tmp, "add", "-A")
        _git(tmp, "commit", "-qm", "head")
        head_sha = _git(tmp, "rev-parse", "HEAD")
        return tmp, base_sha, head_sha

    def _head_out(self, tmp: Path, test_paths: list[str], name: str = "head.out") -> Path:
        lines: list[str] = []
        for tp in test_paths:
            lines.append(f"==> {tp} FAILED (exit 1) in 1.2s")
            lines.append(f"FAIL: test_x ({tp})")
        lines.append(f"==> {len(test_paths)} tests in 1.2s (jobs=2, serial=0); {len(test_paths)} failed")
        for tp in test_paths:
            lines.append(f"FAILED: {tp} (exit 1)")
        p = tmp / name
        p.write_text("\n".join(lines) + "\n", encoding="utf-8")
        return p

    def test_key_isolates_every_dimension_and_shares_across_shards(self) -> None:
        repo, base_sha, head_sha = self._make_repo()
        head_a = self._head_out(repo, ["tests/test_a.py"], "a.out")
        head_b = self._head_out(repo, ["tests/test_b.py"], "b.out")
        wrapper_copy = repo / "new_red_only.sh"
        wrapper_copy.write_bytes(WRAPPER.read_bytes())

        base_env = _clean_env()
        res_a = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard", "1/4", "--paths-file", "/tmp/p1"],
            wrapper_path=wrapper_copy,
            head_out_path=head_a,
            cwd=repo,
            env=base_env,
        )
        self.assertIsNotNone(res_a)
        key_a, _ = res_a  # type: ignore[misc]

        # Different shard + different head_sha + different temp --paths-file for same narrowed pure test -> SAME key!
        other_head = "a" * 40
        res_shard2 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=other_head,
            step_name="python-tests-reading-changes-3",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard=3/4", "--paths-file=/tmp/p2"],
            wrapper_path=wrapper_copy,
            head_out_path=head_a,
            cwd=repo,
            env=base_env,
        )
        self.assertIsNotNone(res_shard2)
        self.assertEqual(res_shard2[0], key_a)  # type: ignore[index]

        # 1. Different base_sha -> different key.
        res_base = base_cache.compute_cache_key(
            base_sha="b" * 40,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard", "1/4"],
            wrapper_path=wrapper_copy,
            head_out_path=head_a,
            cwd=repo,
            env=base_env,
        )
        self.assertNotEqual(res_base[0], key_a)  # type: ignore[index]

        # 2. Different narrowed test IDs -> different key.
        res_tests = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard", "1/4"],
            wrapper_path=wrapper_copy,
            head_out_path=head_b,
            cwd=repo,
            env=base_env,
        )
        self.assertNotEqual(res_tests[0], key_a)  # type: ignore[index]

        # 3. Different check command -> different key.
        res_cmd = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "-I", "scripts/ci/python_tests_reading_changes.py", "--shard", "1/4"],
            wrapper_path=wrapper_copy,
            head_out_path=head_a,
            cwd=repo,
            env=base_env,
        )
        self.assertNotEqual(res_cmd[0], key_a)  # type: ignore[index]

        # 4. Different wrapper script content -> different key.
        wrapper_copy.write_bytes(WRAPPER.read_bytes() + b"\n# changed\n")
        res_script = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard", "1/4"],
            wrapper_path=wrapper_copy,
            head_out_path=head_a,
            cwd=repo,
            env=base_env,
        )
        self.assertNotEqual(res_script[0], key_a)  # type: ignore[index]
        wrapper_copy.write_bytes(WRAPPER.read_bytes())

        # 5. Different platform/arch/python fingerprint -> different key.
        res_plat = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard", "1/4"],
            wrapper_path=wrapper_copy,
            head_out_path=head_a,
            cwd=repo,
            env=base_env,
            platform_fp={"platform": "linux", "machine": "aarch64", "python": "3.12", "runner_os": "", "runner_arch": ""},
        )
        res_plat2 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard", "1/4"],
            wrapper_path=wrapper_copy,
            head_out_path=head_a,
            cwd=repo,
            env=base_env,
            platform_fp={"platform": "linux", "machine": "x86_64", "python": "3.12", "runner_os": "", "runner_arch": ""},
        )
        self.assertNotEqual(res_plat[0], res_plat2[0])  # type: ignore[index]

        # 6. Overlay digest changes -> different key (GHA overlay + land-gate overlay).
        (repo / "scripts/ci").mkdir(parents=True)
        (repo / "scripts/ci/overlaid.py").write_text("v1\n", encoding="utf-8")
        res_ov1 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py"],
            wrapper_path=wrapper_copy,
            head_out_path=head_a,
            cwd=repo,
            env={**base_env, "GITHUB_ACTIONS": "true"},
        )
        (repo / "scripts/ci/overlaid.py").write_text("v2\n", encoding="utf-8")
        res_ov2 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py"],
            wrapper_path=wrapper_copy,
            head_out_path=head_a,
            cwd=repo,
            env={**base_env, "GITHUB_ACTIONS": "true"},
        )
        self.assertNotEqual(res_ov1[0], res_ov2[0])  # type: ignore[index]

    def test_gha_overlay_keys_preserve_copied_modes(self) -> None:
        repo, _, _ = self._make_repo()
        path = repo / "tests/overlay.sh"
        path.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        env = {"GITHUB_ACTIONS": "true"}
        path.chmod(0o644)
        original = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(original)
        self.assertEqual(original, base_cache.compute_overlay_digest(repo, env))
        path.chmod(0o755)
        self.assertNotEqual(original, base_cache.compute_overlay_digest(repo, env))

    def test_gha_overlay_symlink_forces_native_replay(self) -> None:
        repo, _, _ = self._make_repo()
        target = repo / "payload.sh"
        target.write_text("exit 0\n", encoding="utf-8")
        (repo / "tests/overlay.sh").symlink_to(target)
        # lay_base_overlay's shutil.copy2 follows the source symlink. A
        # cache entry cannot ignore its bytes or read an unscoped target.
        self.assertIsNone(base_cache.compute_overlay_digest(repo, {"GITHUB_ACTIONS": "true"}))

    def test_gha_overlay_path_content_boundaries(self) -> None:
        repo, _, _ = self._make_repo()
        env = {"GITHUB_ACTIONS": "true"}
        first, second = repo / "tests/a.bin", repo / "tests/b.bin"
        first.write_bytes(b"first")
        second.write_bytes(b"second")
        original = base_cache.compute_overlay_digest(repo, env)
        second.unlink()
        first.write_bytes(b"first\x00tests/b.bin\x00second")
        self.assertIsNotNone(original)
        self.assertNotEqual(original, base_cache.compute_overlay_digest(repo, env))

    def test_land_overlay_hashes_ignored_bytes_modes_and_directories(self) -> None:
        repo, _, _ = self._make_repo()
        overlay = repo / "land-overlay"
        overlay.mkdir()
        _git(overlay, "init", "-q")
        _git(overlay, "config", "core.filemode", "false")
        (overlay / ".gitignore").write_text("*.local\n")
        tracked = overlay / "guard.sh"
        tracked.write_text("#!/bin/sh\nexit 0\n")
        tracked.chmod(0o644)
        _git(overlay, "add", ".")
        _git(overlay, "commit", "-qm", "overlay")
        env = {"CMUX_LAND_GATE_CI_OVERLAY": str(overlay)}
        # The actual land-gate overlay is a copy, including dotfiles and
        # git-ignored files. A Git checkout itself is an unsupported source.
        self.assertIsNone(base_cache.compute_overlay_digest(repo, env))
        shutil.rmtree(overlay / ".git")
        before = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(before)
        self.assertEqual(before, base_cache.compute_overlay_digest(repo, env))
        tracked.chmod(0o755)
        after_mode = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(after_mode)
        self.assertNotEqual(before, after_mode)
        (overlay / "debug.local").write_bytes(b"ignored but copied")
        after_file = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(after_file)
        self.assertNotEqual(after_mode, after_file)
        (overlay / "empty").mkdir()
        after_dir = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(after_dir)
        self.assertNotEqual(after_file, after_dir)
        (overlay / "link").symlink_to(tracked)
        self.assertIsNone(base_cache.compute_overlay_digest(repo, env))

    def test_land_overlay_binary_records_are_delimited(self) -> None:
        repo, _, _ = self._make_repo()
        overlay = repo / "overlay"
        overlay.mkdir()
        env = {"CMUX_LAND_GATE_CI_OVERLAY": str(overlay)}
        first, second = overlay / "a", overlay / "b"
        first.write_bytes(b"first")
        second.write_bytes(b"second")
        before = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(before)
        second.unlink()
        first.write_bytes(b"first\x00b\x00second")
        self.assertNotEqual(before, base_cache.compute_overlay_digest(repo, env))

    def test_ci_stable_keys_include_exclusions_ignored_files_and_modes(self) -> None:
        repo, _, _ = self._make_repo()
        stable = repo / "stable"
        (stable / "scripts/ci").mkdir(parents=True)
        (stable / "tests").mkdir()
        _git(stable, "init", "-q")
        _git(stable, "config", "core.filemode", "false")
        (stable / ".gitignore").write_text("*.local\n")
        script = stable / "scripts/ci/guard.sh"
        script.write_text("#!/bin/sh\nexit 0\n")
        script.chmod(0o644)
        excluded = stable / "infra-only.txt"
        excluded.write_text("# empty\n")
        _git(stable, "add", ".")
        _git(stable, "commit", "-qm", "stable")
        env = {"CMUX_CI_STABLE_ROOT": str(stable),
               "CMUX_LAND_GATE_WORKTREE": str(repo.resolve())}
        before = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(before)
        self.assertEqual(before, base_cache.compute_overlay_digest(repo, env))
        excluded.write_text("scripts/ci/guard.sh\n")
        after_exclude = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(after_exclude)
        self.assertNotEqual(before, after_exclude)
        excluded.write_text("# empty\n")
        script.chmod(0o755)
        after_mode = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(after_mode)
        self.assertNotEqual(before, after_mode)
        (stable / "tests/generated.local").write_text("copied despite gitignore")
        after_ignored = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(after_ignored)
        self.assertNotEqual(after_mode, after_ignored)
        (stable / "staged/tests").mkdir(parents=True)
        (stable / "staged/tests/test_a.py").write_text("reviewed bytes")
        after_staged = base_cache.compute_overlay_digest(repo, env)
        self.assertIsNotNone(after_staged)
        self.assertNotEqual(after_ignored, after_staged)

    def test_unconfigured_lookup_emits_explicit_skip(self) -> None:
        repo, base_sha, head_sha = self._make_repo()
        args = [sys.executable, "-I", str(CI_DIR / "new_red_only_base_cache.py"),
                "lookup", "--base-sha", base_sha, "--head-sha", head_sha,
                "--step-name", "Checks", "--wrapper", str(WRAPPER),
                "--cwd", str(repo), "--meta-file", str(repo / "meta"),
                "--out-red-lines", str(repo / "reds"),
                "--out-timings", str(repo / "timings"), "--", "true"]
        env = _clean_env()
        env.pop("CMUX_NEW_RED_ONLY_BASE_CACHE_DIR", None)
        proc = subprocess.run(args, env=env, capture_output=True, text=True, check=True)
        self.assertEqual((repo / "meta").read_text(), "status=UNCONFIGURED\n")
        self.assertIn("base-cache SKIP (reason=unconfigured", proc.stdout)
        self.assertFalse((repo / "reds").exists())

    def test_resolve_disk_cache_dir_falls_back_to_job_new_red_only_base_cache(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nro-job-fallback.") as td:
            root = Path(td)
            job_base = root / "job-base"
            job_base.mkdir()
            shared = root / "shared"
            shared.mkdir()
            explicit = root / "explicit"

            # L3 fallback uses NEW_RED_ONLY_BASE_CACHE/verdict-cache when shared dirs are unset/empty.
            env_l3 = _clean_env({"NEW_RED_ONLY_BASE_CACHE": str(job_base)})
            resolved = base_cache.resolve_disk_cache_dir(env_l3, create=True)
            self.assertEqual(resolved, job_base / "verdict-cache")
            self.assertTrue((job_base / "verdict-cache").is_dir())

            # Precedence: CMUX_CI_SHARED_CACHE_DIR beats NEW_RED_ONLY_BASE_CACHE; explicit beats all.
            env_l2 = _clean_env({"CMUX_CI_SHARED_CACHE_DIR": str(shared), "NEW_RED_ONLY_BASE_CACHE": str(job_base)})
            self.assertEqual(base_cache.resolve_disk_cache_dir(env_l2, create=True), shared / base_cache.CACHE_SUBDIR)
            env_l1 = _clean_env({
                "CMUX_NEW_RED_ONLY_BASE_CACHE_DIR": str(explicit),
                "CMUX_CI_SHARED_CACHE_DIR": str(shared),
                "NEW_RED_ONLY_BASE_CACHE": str(job_base),
            })
            self.assertEqual(base_cache.resolve_disk_cache_dir(env_l1, create=True), explicit)

            # Fail-closed: symlinked NEW_RED_ONLY_BASE_CACHE is refused.
            sym = root / "job-base-link"
            sym.symlink_to(job_base)
            self.assertIsNone(base_cache.resolve_disk_cache_dir(_clean_env({"NEW_RED_ONLY_BASE_CACHE": str(sym)}), create=True))

    def test_diff_sensitive_tests_isolate_by_changed_paths_while_bool_head_sha_shares(self) -> None:
        repo, base_sha, head_sha = self._make_repo()
        paths1 = repo / "paths1.txt"
        paths2 = repo / "paths2.txt"
        paths1.write_text("a.yml\n", encoding="utf-8")
        paths2.write_text("b.yml\n", encoding="utf-8")
        head_delta = self._head_out(repo, ["tests/test_delta.py"], "delta.out")
        head_wf = self._head_out(repo, ["tests/test_wf_size.py"], "wf.out")
        head_raw = self._head_out(repo, ["tests/test_head_sha.py"], "raw.out")

        # guard_delta test isolates across different CI_PATHS_FILE contents!
        k_d1 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py"],
            wrapper_path=WRAPPER,
            head_out_path=head_delta,
            cwd=repo,
            env=_clean_env({"CI_PATHS_FILE": str(paths1)}),
        )
        k_d2 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py"],
            wrapper_path=WRAPPER,
            head_out_path=head_delta,
            cwd=repo,
            env=_clean_env({"CI_PATHS_FILE": str(paths2)}),
        )
        self.assertNotEqual(k_d1[0], k_d2[0])  # type: ignore[index]

        # Boolean-only CMUX_GUARDS_HEAD_SHA (test_ci_workflow_file_size idiom) shares across PR head SHAs!
        k_wf1 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py"],
            wrapper_path=WRAPPER,
            head_out_path=head_wf,
            cwd=repo,
            env=_clean_env(),
        )
        k_wf2 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha="c" * 40,
            step_name="python-tests-reading-changes-2",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard", "2/4"],
            wrapper_path=WRAPPER,
            head_out_path=head_wf,
            cwd=repo,
            env=_clean_env(),
        )
        self.assertEqual(k_wf1[0], k_wf2[0])  # type: ignore[index]

        # Direct non-boolean CMUX_GUARDS_HEAD_SHA reader isolates by head_sha!
        k_r1 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha=head_sha,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py"],
            wrapper_path=WRAPPER,
            head_out_path=head_raw,
            cwd=repo,
            env=_clean_env(),
        )
        k_r2 = base_cache.compute_cache_key(
            base_sha=base_sha,
            head_sha="d" * 40,
            step_name="python-tests-reading-changes-1",
            argv=["python3", "scripts/ci/python_tests_reading_changes.py"],
            wrapper_path=WRAPPER,
            head_out_path=head_raw,
            cwd=repo,
            env=_clean_env(),
        )
        self.assertNotEqual(k_r1[0], k_r2[0])  # type: ignore[index]

    def test_extract_head_failed_paths_matches_python_tests_reading_changes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nro-parity.") as td:
            samples = [
                "==> tests/a.py FAILED (exit 1) in 1.0s\nFAIL: test_1 (m.C)\n==> 1 tests in 1.0s (jobs=1, serial=0); 1 failed\nFAILED: tests/a.py (exit 1)\n",
                "==> tests/a.py ok in 1.0s\n==> 1 tests in 1.0s (jobs=1, serial=0); 0 failed\n",
                "==> tests/a.py FAILED (exit 1) in 1.0s\nfree text only\n==> 1 tests in 1.0s (jobs=1, serial=0); 1 failed\n",
                "==> tests/pass.py ok in 0.5s\nOK\n==> tests/a.py FAILED (exit 1) in 1.0s\nTraceback (most recent call last):\n  File \"tests/a.py\", line 1\nAssertionError: boom\n==> 2 tests in 1.5s (jobs=2, serial=0); 1 failed\nFAILED: tests/a.py (exit 1)\n",
                "==> tests/a.py FAILED (exit 1) in 0.2s\nSyntaxError: invalid syntax\n==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\nFAILED: tests/a.py (exit 1)\n",
                "==> tests/a.py FAILED (exit 1) in 0.2s\nprogress...\rFAIL: test_hidden (__main__.Suite)\n==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\nFAILED: tests/a.py (exit 1)\n",
                "==> tests/pass.py ok in 0.5s\nOK\n==> tests/a.py FAILED (exit 124) in 134.5s\nrun_python_test_lane: killed after 134s timeout\n==> 2 tests in 135.0s (jobs=2, serial=0); 1 failed\nFAILED: tests/a.py (exit 124)\n",
                "==> tests/a.py ok in 0.5s\nred: x: y\n==> tests/b.py FAILED (exit 1) in 0.5s\nred: z: w\n==> 2 tests in 1.0s (jobs=2, serial=0); 1 failed\nFAILED: tests/b.py (exit 1)\n",
                "truncated output without summary\n",
            ]
            for i, text in enumerate(samples):
                p = Path(td) / f"s{i}.out"
                p.write_text(text, encoding="utf-8")
                expected = python_tests_reading_changes.head_failed_paths(p)
                got = base_cache.extract_head_failed_paths(p)
                self.assertEqual(got, sorted(expected) if expected is not None else None, f"sample {i}")

    def test_summary_failed_without_unittest_id_narrows_and_shares_cache_key_across_shards(self) -> None:
        """A non-unittest AssertionError or exit-124 timeout narrows via summary FAILED and shares keys across shards."""
        with tempfile.TemporaryDirectory(prefix="nro-narrow-summary.") as td:
            root = Path(td)
            repo = root / "repo"
            repo.mkdir()
            (repo / "tests").mkdir()
            (repo / "tests" / "test_wired.py").write_text("assert False\n", encoding="utf-8")
            (repo / "tests" / "test_route.py").write_text("import time\n", encoding="utf-8")
            base_sha = "1" * 40
            head_sha = "2" * 40
            for name, body, expected_path in (
                (
                    "assertion.out",
                    "==> tests/test_pass.py ok in 1.0s\nOK\n"
                    "==> tests/test_wired.py FAILED (exit 1) in 3.7s\nTraceback (most recent call last):\n  File \"tests/test_wired.py\", line 1\nAssertionError: missing\n"
                    "==> 2 tests in 4.7s (jobs=8, serial=0); 1 failed\n"
                    "FAILED: tests/test_wired.py (exit 1)\n",
                    "tests/test_wired.py",
                ),
                (
                    "timeout.out",
                    "==> tests/test_pass.py ok in 1.0s\nOK\n"
                    "==> tests/test_route.py FAILED (exit 124) in 134.5s\nrun_python_test_lane: killed after 134s timeout\n"
                    "==> 2 tests in 135.5s (jobs=8, serial=0); 1 failed\n"
                    "FAILED: tests/test_route.py (exit 124)\n",
                    "tests/test_route.py",
                ),
            ):
                head_out = root / name
                head_out.write_text(body, encoding="utf-8")
                self.assertEqual(base_cache.extract_head_failed_paths(head_out), [expected_path])
                self.assertEqual(python_tests_reading_changes.head_failed_paths(head_out), {expected_path})
                res1 = base_cache.compute_cache_key(
                    base_sha=base_sha,
                    head_sha=head_sha,
                    step_name="python-tests-reading-changes-2",
                    argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard", "2/4", "--paths-file", "/tmp/p1"],
                    wrapper_path=WRAPPER,
                    head_out_path=head_out,
                    cwd=repo,
                    env=_clean_env(),
                )
                res2 = base_cache.compute_cache_key(
                    base_sha=base_sha,
                    head_sha="3" * 40,
                    step_name="python-tests-reading-changes-3",
                    argv=["python3", "scripts/ci/python_tests_reading_changes.py", "--shard", "3/4", "--paths-file", "/tmp/p2"],
                    wrapper_path=WRAPPER,
                    head_out_path=head_out,
                    cwd=repo,
                    env=_clean_env(),
                )
                self.assertIsNotNone(res1)
                self.assertIsNotNone(res2)
                self.assertEqual(res1[0], res2[0])


class DiskAndPrismdStorageTest(unittest.TestCase):
    def test_disk_atomic_write_validation_corrupt_expired_and_pruning(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nro-disk.") as td:
            cdir = Path(td)
            base_sha = "1" * 40
            key = "a" * 64
            now = 1_800_000_000.0
            payload = base_cache.build_entry_payload(
                cache_key=key,
                base_sha=base_sha,
                step_name="chk",
                base_rc=1,
                red_lines=["FAIL: test_x (m.C)"],
                timings={"tests/test_x.py": 4.5},
                now=now,
            )
            assert payload is not None
            self.assertTrue(base_cache.disk_put(cdir, key, payload))
            entry = base_cache.disk_get(cdir, key, expected_base_sha=base_sha, now=now + 10)
            self.assertIsNotNone(entry)
            self.assertEqual(entry["base_rc"], 1)  # type: ignore[index]
            self.assertEqual(entry["red_lines"], ["FAIL: test_x (m.C)"])  # type: ignore[index]
            self.assertEqual(entry["timings"], {"tests/test_x.py": 4.5})  # type: ignore[index]

            # Expired entry returns None and unlinks itself.
            self.assertIsNone(
                base_cache.disk_get(cdir, key, expected_base_sha=base_sha, now=now + base_cache.TTL_SECONDS + 5)
            )
            self.assertFalse((cdir / f"{key}.json").exists())

            # Corrupt JSON returns None and unlinks itself.
            (cdir / f"{key}.json").write_text("{corrupt json", encoding="utf-8")
            self.assertIsNone(base_cache.disk_get(cdir, key, expected_base_sha=base_sha, now=now))
            self.assertFalse((cdir / f"{key}.json").exists())

            # Key mismatch / base_sha mismatch / bad base_rc fail closed.
            bad_base = json.loads(payload.decode("utf-8"))
            bad_base["base_sha"] = "2" * 40
            (cdir / f"{key}.json").write_text(json.dumps(bad_base), encoding="utf-8")
            self.assertIsNone(base_cache.disk_get(cdir, key, expected_base_sha=base_sha, now=now))

            # Bounded pruning by max_entries + stale tmp cleanup.
            stale_tmp = cdir / ".tmp.stale.123.abcd"
            stale_tmp.write_text("partial", encoding="utf-8")
            old_ts = time.time() - base_cache.STALE_TMP_AGE_S - 60
            os.utime(stale_tmp, (old_ts, old_ts))

            for idx in range(5):
                k_i = f"{idx:064x}"
                p_i = base_cache.build_entry_payload(
                    cache_key=k_i,
                    base_sha=base_sha,
                    step_name="chk",
                    base_rc=1,
                    red_lines=[],
                    timings={},
                )
                assert p_i is not None
                fp = cdir / f"{k_i}.json"
                fp.write_bytes(p_i)
                t_i = time.time() - (50 - idx * 5)
                os.utime(fp, (t_i, t_i))

            removed = base_cache.prune_disk_cache(cdir, max_entries=3)
            self.assertGreaterEqual(removed, 3)  # 1 stale tmp + 2 surplus entries
            self.assertFalse(stale_tmp.exists())
            remaining = sorted(p.name for p in cdir.glob("*.json"))
            self.assertEqual(len(remaining), 3)
            self.assertEqual(remaining, [f"{i:064x}.json" for i in (2, 3, 4)])

    def test_prismd_af_unix_hit_put_ttl_timeout_and_size_cap(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nro-prism.", dir="/tmp") as td:
            sock_path = Path(td) / "prismd.sock"
            base_sha = "3" * 40
            key = "b" * 64
            payload = base_cache.build_entry_payload(
                cache_key=key,
                base_sha=base_sha,
                step_name="chk",
                base_rc=1,
                red_lines=["FAIL: test_prism (m.C)"],
                timings={"tests/test_prism.py": 2.25},
            )
            assert payload is not None

            with _MockPrismdServer(sock_path) as srv:
                # Miss before PUT.
                self.assertIsNone(base_cache.prism_get(str(sock_path), key, expected_base_sha=base_sha))
                # PUT sends X-Prism-TTL-Seconds: 86400.
                self.assertTrue(base_cache.prism_put(str(sock_path), key, payload))
                put_reqs = [r for r in srv.requests if r[0] == "PUT"]
                self.assertEqual(len(put_reqs), 1)
                self.assertEqual(put_reqs[0][1], f"/v1/ac/{base_cache.PRISM_AC_SCOPE}/{key}")
                self.assertEqual(put_reqs[0][2].get("x-prism-ttl-seconds"), "86400")
                self.assertEqual(put_reqs[0][2].get("content-type"), "application/json")

                # GET returns validated hit.
                hit = base_cache.prism_get(str(sock_path), key, expected_base_sha=base_sha)
                self.assertIsNotNone(hit)
                self.assertEqual(hit["red_lines"], ["FAIL: test_prism (m.C)"])  # type: ignore[index]
                self.assertEqual(hit["timings"], {"tests/test_prism.py": 2.25})  # type: ignore[index]

                # Oversized payload (> 64 KiB) fails closed without hitting socket.
                big = b"{" + b"x" * (base_cache.PRISM_AC_MAX_BYTES + 10) + b"}"
                self.assertFalse(base_cache.prism_put(str(sock_path), key, big))
                self.assertEqual(len([r for r in srv.requests if r[0] == "PUT"]), 1)

            # Blocked/hung daemon times out deterministically without waiting for a server response.
            slow_sock = Path(td) / "slow.sock"
            unblock = threading.Event()
            with _MockPrismdServer(slow_sock, block_event=unblock) as slow_srv:
                try:
                    got = base_cache.prism_get(str(slow_sock), key, expected_base_sha=base_sha, timeout=0.1)
                    self.assertIsNone(got)
                    self.assertFalse(
                        slow_srv.responded.is_set(),
                        "prism_get must time out before the blocked server responds",
                    )
                finally:
                    unblock.set()

            # Rule #0 Yield-If-Set: explicit empty PRISM_DAEMON_SOCKET disables prismd.
            self.assertIsNone(base_cache.resolve_prism_socket({"PRISM_DAEMON_SOCKET": ""}))

    def test_fail_closed_put_refuses_timeout_signal_and_budget_skip(self) -> None:
        with tempfile.TemporaryDirectory(prefix="nro-refuse.") as td:
            root = Path(td)
            shared = root / "shared"
            shared.mkdir()
            base_sha = "4" * 40
            key = "c" * 64
            base_out = root / "base.out"
            base_out.write_text("==> tests/a.py FAILED (exit 1) in 1.0s\nnot run (past the budget): tests/b.py\n", encoding="utf-8")
            env = _clean_env({"CMUX_CI_SHARED_CACHE_DIR": str(shared)})

            for label, extra_args in (
                ("timeout-124", ["--base-rc", "124", "--step-name", "chk"]),
                ("signal-137", ["--base-rc", "137", "--step-name", "chk"]),
                ("budget-skip", ["--base-rc", "1", "--step-name", "python-tests-reading-changes-1", "--base-out", str(base_out)]),
            ):
                with self.subTest(case=label):
                    proc = subprocess.run(
                        [
                            sys.executable,
                            "-I",
                            str(CI_DIR / "new_red_only_base_cache.py"),
                            "put",
                            "--key",
                            key,
                            "--base-sha",
                            base_sha,
                            *extra_args,
                        ],
                        capture_output=True,
                        text=True,
                        env=env,
                        check=True,
                    )
                    self.assertIn("base-cache SKIP", proc.stdout)
                    cache_file = shared / base_cache.CACHE_SUBDIR / f"{key}.json"
                    self.assertFalse(cache_file.exists())


class EndToEndWrapperCacheTest(unittest.TestCase):
    def _make_git_spy(self, spy_dir: Path, log_file: Path) -> str:
        real_git = shutil.which("git")
        assert real_git is not None
        spy = spy_dir / "git"
        spy.write_text(
            "#!/usr/bin/env bash\n"
            'if [[ "$1" == worktree && "$2" == add ]]; then echo add >> "$WORKTREE_LOG"; fi\n'
            f'exec {shlex.quote(real_git)} "$@"\n',
            encoding="utf-8",
        )
        spy.chmod(0o755)
        return str(spy_dir) + os.pathsep + os.environ.get("PATH", "/usr/bin:/bin")

    def _make_two_pr_repos(self, base_body: str, pr1_body: str, pr2_body: str) -> tuple[Path, Path, str]:
        """Build two PR repos sharing the exact same base commit SHA."""
        tmp = Path(tempfile.mkdtemp(prefix="nro-e2e."))
        self.addCleanup(shutil.rmtree, tmp, True)
        pr1 = tmp / "pr1"
        pr1.mkdir()
        _git(pr1, "init", "-q")
        (pr1 / "check.sh").write_text(
            '#!/usr/bin/env bash\n'
            'if [[ -n "${RUN_LOG:-}" ]]; then echo "$(pwd)" >> "$RUN_LOG"; fi\n'
            'f="$(dirname "$0")/out"\n'
            '[ -s "$f" ] || exit 0\n'
            'cat "$f"\n'
            'exit 1\n',
            encoding="utf-8",
        )
        (pr1 / "out").write_text(base_body, encoding="utf-8")
        _git(pr1, "add", "-A")
        _git(pr1, "commit", "-qm", "base")
        base_sha = _git(pr1, "rev-parse", "HEAD")

        pr2 = tmp / "pr2"
        shutil.copytree(pr1, pr2)

        (pr1 / "out").write_text(pr1_body, encoding="utf-8")
        _git(pr1, "add", "-A")
        _git(pr1, "commit", "--allow-empty", "-qm", "pr1")

        (pr2 / "out").write_text(pr2_body, encoding="utf-8")
        _git(pr2, "add", "-A")
        _git(pr2, "commit", "--allow-empty", "-qm", "pr2")
        return pr1, pr2, base_sha

    def test_hit_skips_worktree_checkout_and_base_execution_while_catching_new_reds(self) -> None:
        base_red = "FAIL: test_base_red (m.C)\n"
        pr1, pr2, _ = self._make_two_pr_repos(base_red, base_red, base_red)
        with tempfile.TemporaryDirectory(prefix="nro-e2e-cache.") as td:
            root = Path(td)
            shared = root / "shared"
            shared.mkdir()
            spy_dir = root / "spy"
            spy_dir.mkdir()
            wt_log = root / "wt.log"
            run_log = root / "runs.log"
            excused1 = root / "excused1.txt"
            excused2 = root / "excused2.txt"
            spy_path = self._make_git_spy(spy_dir, wt_log)

            common_env = _clean_env(
                {
                    "CMUX_CI_SHARED_CACHE_DIR": str(shared),
                    "PATH": spy_path,
                    "WORKTREE_LOG": str(wt_log),
                    "RUN_LOG": str(run_log),
                }
            )
            # PR 1: MISS -> checks out base once, runs head + base (2 invocations), populates cache.
            p1 = subprocess.run(
                ["bash", str(WRAPPER), "guard-check", "--", "bash", "check.sh"],
                cwd=pr1,
                capture_output=True,
                text=True,
                env={**common_env, "CI_NEW_RED_ONLY_EXCUSED_FILE": str(excused1)},
                stdin=subprocess.DEVNULL,
            )
            out1 = p1.stdout + p1.stderr
            self.assertEqual(p1.returncode, 0, out1)
            self.assertIn("[new-red-only] base-cache MISS", out1)
            self.assertIn("[new-red-only] base-cache PUT", out1)
            self.assertEqual(len(wt_log.read_text().splitlines()), 1)
            self.assertEqual(len(run_log.read_text().splitlines()), 2)
            self.assertEqual(excused1.read_text().splitlines(), ["guard-check"])

            # PR 2 (same base_sha, same pre-existing red): HIT -> ZERO git worktree add, ZERO base execution!
            p2 = subprocess.run(
                ["bash", str(WRAPPER), "guard-check", "--", "bash", "check.sh"],
                cwd=pr2,
                capture_output=True,
                text=True,
                env={**common_env, "CI_NEW_RED_ONLY_EXCUSED_FILE": str(excused2)},
                stdin=subprocess.DEVNULL,
            )
            out2 = p2.stdout + p2.stderr
            self.assertEqual(p2.returncode, 0, out2)
            self.assertIn("[new-red-only] base-cache HIT (source=disk", out2)
            self.assertEqual(len(wt_log.read_text().splitlines()), 1, "cache HIT must skip git worktree add")
            self.assertEqual(len(run_log.read_text().splitlines()), 3, "cache HIT must only run head, not base")
            self.assertEqual(excused2.read_text().splitlines(), ["guard-check"])

            # PR 2 with a NEW regression on top of base red: cache HIT MUST STILL FAIL the PR!
            (pr2 / "out").write_text(base_red + "FAIL: test_new_pr_regression (m.C)\n", encoding="utf-8")
            _git(pr2, "add", "-A")
            _git(pr2, "commit", "--amend", "-qm", "pr2-regression")
            excused3 = root / "excused3.txt"
            p3 = subprocess.run(
                ["bash", str(WRAPPER), "guard-check", "--", "bash", "check.sh"],
                cwd=pr2,
                capture_output=True,
                text=True,
                env={**common_env, "CI_NEW_RED_ONLY_EXCUSED_FILE": str(excused3)},
                stdin=subprocess.DEVNULL,
            )
            out3 = p3.stdout + p3.stderr
            self.assertNotEqual(p3.returncode, 0, out3)
            self.assertIn("[new-red-only] base-cache HIT", out3)
            self.assertIn("test_new_pr_regression", out3)
            self.assertFalse(excused3.exists())
            self.assertEqual(len(wt_log.read_text().splitlines()), 1)
            self.assertEqual(len(run_log.read_text().splitlines()), 4)

            # Corrupt cache entry transparently falls back to normal base replay and heals cache!
            cache_files = list((shared / base_cache.CACHE_SUBDIR).glob("*.json"))
            self.assertEqual(len(cache_files), 1)
            cache_files[0].write_text("{broken json", encoding="utf-8")
            p_corrupt = subprocess.run(
                ["bash", str(WRAPPER), "guard-check", "--", "bash", "check.sh"],
                cwd=pr1,
                capture_output=True,
                text=True,
                env=common_env,
                stdin=subprocess.DEVNULL,
            )
            out_corrupt = p_corrupt.stdout + p_corrupt.stderr
            self.assertEqual(p_corrupt.returncode, 0, out_corrupt)
            self.assertIn("[new-red-only] base-cache MISS", out_corrupt)
            self.assertIn("[new-red-only] base-cache PUT", out_corrupt)
            self.assertEqual(len(wt_log.read_text().splitlines()), 2)
            self.assertEqual(len(run_log.read_text().splitlines()), 6)

            # Kill switch CMUX_NEW_RED_ONLY_BASE_CACHE=0 forces normal base worktree checkout + replay!
            p4 = subprocess.run(
                ["bash", str(WRAPPER), "guard-check", "--", "bash", "check.sh"],
                cwd=pr1,
                capture_output=True,
                text=True,
                env={**common_env, "CMUX_NEW_RED_ONLY_BASE_CACHE": "0"},
                stdin=subprocess.DEVNULL,
            )
            out4 = p4.stdout + p4.stderr
            self.assertEqual(p4.returncode, 0, out4)
            self.assertNotIn("base-cache HIT", out4)
            self.assertEqual(len(wt_log.read_text().splitlines()), 3, "kill switch must run base checkout")
            self.assertEqual(len(run_log.read_text().splitlines()), 8)

    def test_land_overlay_mode_change_replays_before_excusing_a_red(self) -> None:
        red = "FAIL: test_red (m.C)\n"
        pr1, pr2, _ = self._make_two_pr_repos(red, red, red)
        with tempfile.TemporaryDirectory(prefix="nro-land.") as td:
            root = Path(td)
            shared, spy, overlay = (root / name for name in ("shared", "spy", "overlay"))
            for path in (shared, spy, overlay):
                path.mkdir()
            guard = overlay / "guard.local"
            guard.write_text(red)
            guard.chmod(0o755)
            wt_log = root / "wt.log"
            env = _clean_env({
                "CMUX_CI_SHARED_CACHE_DIR": str(shared),
                "CMUX_LAND_GATE_CI_OVERLAY": str(overlay),
                "PATH": self._make_git_spy(spy, wt_log),
                "WORKTREE_LOG": str(wt_log),
            })
            # Head still reports the red. Native base replay copies the
            # overlay; the check is green if the copied file is not executable.
            command = ["bash", str(WRAPPER), "guard-check", "--", "bash", "-c",
                       "if [ -f scripts/ci/guard.local ]; then "
                       "[ -x scripts/ci/guard.local ] || exit 0; "
                       "cat scripts/ci/guard.local; else cat out; fi; exit 1"]

            def run(repo: Path, settings: dict[str, str]) -> subprocess.CompletedProcess:
                return subprocess.run(command, cwd=repo, env=settings, text=True,
                                      capture_output=True, stdin=subprocess.DEVNULL)

            first = run(pr1, env)
            self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
            self.assertIn("base-cache PUT", first.stdout + first.stderr)
            second = run(pr2, env)
            self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
            self.assertIn("base-cache HIT", second.stdout + second.stderr)
            self.assertEqual(len(wt_log.read_text().splitlines()), 1)

            guard.chmod(0o644)
            changed = run(pr2, env)
            fresh = run(pr2, {**env, "CMUX_NEW_RED_ONLY_BASE_CACHE": "0"})
            self.assertNotEqual(fresh.returncode, 0, fresh.stdout + fresh.stderr)
            self.assertEqual(changed.returncode, fresh.returncode, changed.stdout + changed.stderr)
            self.assertIn("base-cache MISS", changed.stdout + changed.stderr)
            self.assertEqual(len(wt_log.read_text().splitlines()), 3)

    def test_prismd_l1_hit_skips_checkout_without_disk_cache(self) -> None:
        base_red = "FAIL: test_prism_e2e (m.C)\n"
        pr1, pr2, _ = self._make_two_pr_repos(base_red, base_red, base_red)
        with tempfile.TemporaryDirectory(prefix="nro-pe2e.", dir="/tmp") as td:
            root = Path(td)
            sock_path = root / "prismd.sock"
            spy_dir = root / "spy"
            spy_dir.mkdir()
            wt_log = root / "wt.log"
            spy_path = self._make_git_spy(spy_dir, wt_log)

            with _MockPrismdServer(sock_path) as srv:
                env = _clean_env(
                    {
                        "PRISM_DAEMON_SOCKET": str(sock_path),
                        "CMUX_CI_SHARED_CACHE_DIR": "",
                        "PATH": spy_path,
                        "WORKTREE_LOG": str(wt_log),
                    }
                )
                p1 = subprocess.run(
                    ["bash", str(WRAPPER), "prism-guard", "--", "bash", "check.sh"],
                    cwd=pr1,
                    capture_output=True,
                    text=True,
                    env=env,
                    stdin=subprocess.DEVNULL,
                )
                out1 = p1.stdout + p1.stderr
                self.assertEqual(p1.returncode, 0, out1)
                self.assertIn("[new-red-only] base-cache MISS", out1)
                self.assertIn("stored=prismd", out1)
                self.assertEqual(len(wt_log.read_text().splitlines()), 1)

                p2 = subprocess.run(
                    ["bash", str(WRAPPER), "prism-guard", "--", "bash", "check.sh"],
                    cwd=pr2,
                    capture_output=True,
                    text=True,
                    env=env,
                    stdin=subprocess.DEVNULL,
                )
                out2 = p2.stdout + p2.stderr
                self.assertEqual(p2.returncode, 0, out2)
                self.assertIn("[new-red-only] base-cache HIT (source=prismd", out2)
                self.assertEqual(len(wt_log.read_text().splitlines()), 1, "prismd HIT must skip git worktree add")
                self.assertTrue(any(r[0] == "PUT" and r[2].get("x-prism-ttl-seconds") == "86400" for r in srv.requests))

    def test_cached_green_base_fails_pr_without_checkout_and_cached_timings_excuse_head_timeout(self) -> None:
        # 1. Green base cached -> second PR fails without checkout.
        pr1, pr2, _ = self._make_two_pr_repos("", "FAIL: own1 (m.C)\n", "FAIL: own2 (m.C)\n")
        with tempfile.TemporaryDirectory(prefix="nro-green.") as td:
            root = Path(td)
            shared = root / "shared"
            shared.mkdir()
            spy_dir = root / "spy"
            spy_dir.mkdir()
            wt_log = root / "wt.log"
            env = _clean_env(
                {
                    "CMUX_CI_SHARED_CACHE_DIR": str(shared),
                    "PATH": self._make_git_spy(spy_dir, wt_log),
                    "WORKTREE_LOG": str(wt_log),
                }
            )
            p1 = subprocess.run(
                ["bash", str(WRAPPER), "green-base", "--", "bash", "check.sh"],
                cwd=pr1,
                capture_output=True,
                text=True,
                env=env,
                stdin=subprocess.DEVNULL,
            )
            self.assertNotEqual(p1.returncode, 0, p1.stdout + p1.stderr)
            self.assertEqual(len(wt_log.read_text().splitlines()), 1)

            p2 = subprocess.run(
                ["bash", str(WRAPPER), "green-base", "--", "bash", "check.sh"],
                cwd=pr2,
                capture_output=True,
                text=True,
                env=env,
                stdin=subprocess.DEVNULL,
            )
            out2 = p2.stdout + p2.stderr
            self.assertNotEqual(p2.returncode, 0, out2)
            self.assertIn("base-cache HIT", out2)
            self.assertIn("the base ", out2)
            self.assertEqual(len(wt_log.read_text().splitlines()), 1)

        # 2. Cached base timings preserve cmux#81535 head-timeout pace comparison.
        base_out = "==> tests/test_a.py ok in 145.0s\n==> tests/test_b.py FAILED (exit 1) in 3.0s\nFAILED: tests/test_b.py (exit 1)\n"
        head_out = (
            "==> tests/test_a.py FAILED (exit 124) in 134.4s\n"
            "==> tests/test_b.py FAILED (exit 1) in 3.1s\n"
            "FAILED: tests/test_a.py (exit 124)\n"
            "FAILED: tests/test_b.py (exit 1)\n"
        )
        t1, t2, _ = self._make_two_pr_repos(base_out, head_out, head_out)
        with tempfile.TemporaryDirectory(prefix="nro-pace.") as td:
            shared = Path(td) / "shared"
            shared.mkdir()
            env = _clean_env({"CMUX_CI_SHARED_CACHE_DIR": str(shared)})
            r1 = subprocess.run(
                ["bash", str(WRAPPER), "pace-check", "--", "bash", "check.sh"],
                cwd=t1,
                capture_output=True,
                text=True,
                env=env,
                stdin=subprocess.DEVNULL,
            )
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            r2 = subprocess.run(
                ["bash", str(WRAPPER), "pace-check", "--", "bash", "check.sh"],
                cwd=t2,
                capture_output=True,
                text=True,
                env=env,
                stdin=subprocess.DEVNULL,
            )
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("base-cache HIT", r2.stdout + r2.stderr)



class ParallelOverlayDigestParityTests(unittest.TestCase):
    def test_parallel_hash_tree_matches_sequential_reference(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-bc-par-") as td:
            root = Path(td)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "tests").mkdir(parents=True)
            for i in range(24):
                (root / f"scripts/ci/f{i:02d}.py").write_text(f"val = {i}\n", encoding="utf-8")
                (root / f"tests/test_{i:02d}.py").write_text(f"t = {i}\n", encoding="utf-8")
            got = base_cache._hash_tree(root, ("scripts/ci", "tests"))
            self.assertIsNotNone(got)
            # Re-verify mutating a single byte changes the parallel digest.
            (root / "scripts/ci/f17.py").write_text("val = 999\n", encoding="utf-8")
            got2 = base_cache._hash_tree(root, ("scripts/ci", "tests"))
            self.assertIsNotNone(got2)
            self.assertNotEqual(got, got2)



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    method_prio = {name: idx for idx, name in enumerate(())}
    work.sort(key=lambda item: (method_prio.get(item[1], 99), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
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
    return 0 if ok else 1



class WorktreeCheckoutAndCleanupTests(unittest.TestCase):
    def test_new_red_only_and_guards_reached_disable_fsync_and_parallel_cleanup(self) -> None:
        nro = (CI_DIR / "new_red_only.sh").read_text(encoding="utf-8")
        self.assertIn("=checkout.workers", nro)
        self.assertIn("=gc.auto", nro)
        self.assertIn("=maintenance.auto", nro)
        self.assertIn("=core.fsync", nro)
        self.assertIn("fast_remove_worktree", nro)
        self.assertIn("worktree prune", nro)

        gr = (CI_DIR / "guards_reached.sh").read_text(encoding="utf-8")
        wt_lines = [ln for ln in gr.splitlines() if "worktree add" in ln and not ln.lstrip().startswith("#")]
        self.assertTrue(wt_lines)
        for ln in wt_lines:
            self.assertIn("checkout.workers=0", ln)
            self.assertIn("gc.auto=0", ln)
            self.assertIn("maintenance.auto=false", ln)
            self.assertIn("core.fsync=none", ln)
        self.assertIn("worktree prune", gr)


class Wave4OverlayScopingTests(unittest.TestCase):
    def test_hash_tree_ignores_pycache_and_scoped_command_survives_unrelated_overlay_churn(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="nro-w4-") as td:
            root = Path(td)
            stable = root / "ci_stable"
            (stable / "scripts" / "ci" / "__pycache__").mkdir(parents=True)
            (stable / "tests").mkdir(parents=True)
            (stable / "staged").mkdir(parents=True)
            (stable / "scripts" / "ci" / "fast_gate_cargo_locks.py").write_text("# v1\n", encoding="utf-8")
            (stable / "scripts" / "ci" / "staged_tests.py").write_text("# v1\n", encoding="utf-8")
            (stable / "scripts" / "ci" / "unrelated.py").write_text("u = 1\n", encoding="utf-8")
            (stable / "tests" / "test_unrelated.py").write_text("t = 1\n", encoding="utf-8")
            (stable / "infra-only.txt").write_text("", encoding="utf-8")
            (stable / "scripts" / "ci" / "__pycache__" / "foo.cpython-312.pyc").write_bytes(b"pyc1")

            repo = root / "repo"
            repo.mkdir()
            env = {
                "CMUX_CI_STABLE_ROOT": str(stable),
                "CMUX_LAND_GATE_WORKTREE": os.path.realpath(str(repo)),
            }

            d1 = base_cache.compute_overlay_digest(repo, env)
            self.assertIsNotNone(d1)
            (stable / "scripts" / "ci" / "__pycache__" / "foo.cpython-312.pyc").write_bytes(b"pyc2-changed")
            d2 = base_cache.compute_overlay_digest(repo, env)
            self.assertEqual(d1, d2)

            scoped = base_cache._command_scoped_overlay_paths(
                ["python3", "scripts/ci/fast_gate_cargo_locks.py", "--base", "abc"],
                python_reader=False,
            )
            self.assertIsNotNone(scoped)
            s1 = base_cache.compute_overlay_digest(repo, env, relevant_paths=scoped)
            (stable / "scripts" / "ci" / "unrelated.py").write_text("u = 2\n", encoding="utf-8")
            (stable / "tests" / "test_unrelated.py").write_text("t = 2\n", encoding="utf-8")
            s2 = base_cache.compute_overlay_digest(repo, env, relevant_paths=scoped)
            self.assertEqual(s1, s2, "unrelated overlay churn must not bust scoped command base cache")

            (stable / "scripts" / "ci" / "fast_gate_cargo_locks.py").write_text("# v2\n", encoding="utf-8")
            s3 = base_cache.compute_overlay_digest(repo, env, relevant_paths=scoped)
            self.assertNotEqual(s2, s3, "mutating scoped command script must invalidate")

            self.assertIsNone(
                base_cache._command_scoped_overlay_paths(
                    ["python3", "scripts/ci/python_tests_reading_changes.py"],
                    python_reader=True,
                )
            )
            self.assertIsNone(
                base_cache._command_scoped_overlay_paths(
                    ["python3", "scripts/ci/unknown_tool.py"],
                    python_reader=False,
                )
            )

    def test_python_lane_shell_guards_and_ci_guards_ignore_pycache_and_scope_overlay_scan(self) -> None:
        import run_ci_guards
        import run_python_test_lane
        import shell_guards_reading_changes

        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ovl-scan-w4-") as td:
            repo = Path(td) / "repo"
            (repo / "scripts" / "ci" / "__pycache__").mkdir(parents=True)
            (repo / "tests" / "__pycache__").mkdir(parents=True)
            (repo / "scripts" / "ci" / "a.py").write_text("a = 1\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "b.py").write_text("b = 1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(repo), "add", "scripts/ci/a.py", "scripts/ci/b.py"], check=True)
            subprocess.run(
                [
                    "git", "-C", str(repo),
                    "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                    "commit", "-qm", "init",
                ],
                check=True,
            )
            (repo / "scripts" / "ci" / "__pycache__" / "a.cpython-312.pyc").write_bytes(b"pyc")
            (repo / "tests" / "__pycache__" / "t.cpython-312.pyc").write_bytes(b"pyc")
            self.assertEqual(run_python_test_lane._prism_overlay_scan(repo), {})
            self.assertEqual(shell_guards_reading_changes._prism_overlay_scan(repo), {})
            self.assertEqual(run_ci_guards._prism_overlay_scan(repo), {})

            (repo / "scripts" / "ci" / "b.py").write_text("b = 2\n", encoding="utf-8")
            scan = run_ci_guards._prism_overlay_scan(repo)
            self.assertIsNotNone(scan)
            assert scan is not None
            self.assertEqual(
                run_ci_guards._prism_overlay_digest_from_scan(scan, relevant_paths=("scripts/ci/a.py",)),
                "",
            )
            self.assertTrue(
                run_ci_guards._prism_overlay_digest_from_scan(scan, relevant_paths=("scripts/ci/b.py",))
            )

            link = repo / "scripts" / "ci" / "bad_link.py"
            os.symlink(str(repo / "scripts" / "ci" / "a.py"), str(link))
            self.assertIsNone(run_python_test_lane._prism_overlay_scan(repo))
            self.assertIsNone(shell_guards_reading_changes._prism_overlay_scan(repo))
            self.assertIsNone(run_ci_guards._prism_overlay_scan(repo))

if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_NEW_RED_ONLY_BASE_CACHE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
