#!/usr/bin/env python3
"""Unit tests for fail-open prismd L1 Action Caching in reuse_package_results.py."""
from __future__ import annotations

import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CI = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(CI))
import reuse_package_results as rpr  # noqa: E402


class _FakePrismd:
    def __init__(self, sock_path: Path) -> None:
        self.sock_path = sock_path
        self.store: dict[str, bytes] = {}
        self.requests: list[tuple[str, str, dict[str, str]]] = []
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(str(sock_path))
        self._sock.listen(16)
        self._sock.settimeout(0.05)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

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
            conn.settimeout(1.0)
            buf = b""
            while b"\r\n\r\n" not in buf:
                chunk = conn.recv(4096)
                if not chunk:
                    return
                buf += chunk
            head, rest = buf.split(b"\r\n\r\n", 1)
            lines = head.decode("latin1").split("\r\n")
            method, path, _ = lines[0].split(" ", 2)
            hdrs: dict[str, str] = {}
            for line in lines[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    hdrs[k.strip().lower()] = v.strip()
            clen = int(hdrs.get("content-length", "0"))
            while len(rest) < clen:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                rest += chunk
            body = rest[:clen]
            with self._lock:
                self.requests.append((method, path, hdrs))
                if method == "POST" and path == "/v1/ac/has":
                    req_keys = json.loads(body.decode("utf-8")).get("keys", [])
                    present = [k for k in req_keys if f"/v1/ac/{k}" in self.store]
                    out = json.dumps({"present": present}).encode("utf-8")
                    resp = f"HTTP/1.1 200 OK\r\nContent-Length: {len(out)}\r\nConnection: close\r\n\r\n".encode() + out
                elif method == "GET":
                    val = self.store.get(path)
                    if val is not None:
                        resp = f"HTTP/1.1 200 OK\r\nContent-Length: {len(val)}\r\nConnection: close\r\n\r\n".encode() + val
                    else:
                        resp = b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                elif method == "PUT":
                    self.store[path] = body
                    resp = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                else:
                    resp = b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.sendall(resp)
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2.0)


def _init_clean_repo(path: Path) -> Path:
    path.mkdir(parents=True, exist_ok=True)
    (path / "Package.swift").write_text("// swift\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(path), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(path), "add", "-A"], check=True)
    subprocess.run(
        [
            "git",
            "-C",
            str(path),
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-qm",
            "init",
        ],
        check=True,
    )
    return path


class ReusePackageResultsPrismTests(unittest.TestCase):
    def test_record_warm_hit_skips_github_and_key_change_misses(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rpr-") as td:
            base = Path(td)
            repo = _init_clean_repo(base / "repo")
            sock_path = base / "prismd.sock"
            srv = _FakePrismd(sock_path)
            self.addCleanup(srv.close)

            keys_file = base / "keys.json"
            keys_v1 = {"CmuxRemote": "a" * 64, "CmuxUpdater": "b" * 64}
            keys_file.write_text(json.dumps(keys_v1), encoding="utf-8")

            # Record verified passes via CLI --record-packages.
            with mock.patch.dict(os.environ, {"PRISM_DAEMON_SOCKET": str(sock_path)}, clear=False):
                rc = rpr.main([
                    "--keys", str(keys_file),
                    "--repo", str(repo),
                    "--record-packages", "CmuxRemote", "CmuxUpdater",
                ])
            self.assertEqual(rc, 0)
            self.assertEqual(len(srv.store), 2)
            self.assertTrue(
                all(
                    hdrs.get("x-prism-ttl-seconds") == str(rpr._PRISM_PKG_AC_TTL_S)
                    for m, _p, hdrs in srv.requests
                    if m == "PUT"
                )
            )

            # Warm lookup hits BOTH packages in 1 RTT (POST /v1/ac/has) with ZERO GitHub API calls.
            selected_file = base / "selected.txt"
            reused_file = base / "reused.txt"
            selected_file.write_text("CmuxRemote\nCmuxUpdater\n", encoding="utf-8")
            srv.requests.clear()
            gh_calls = [0]

            def fail_if_gh_called():
                gh_calls[0] += 1
                raise AssertionError("GitHub fallback must not run when all packages hit prismd L1")

            reused, prism_set = rpr.apply_with_prism(
                selected_file,
                keys_file,
                fail_if_gh_called,
                repo=repo,
                env={"PRISM_DAEMON_SOCKET": str(sock_path)},
            )
            self.assertEqual(reused, ["CmuxRemote", "CmuxUpdater"])
            self.assertEqual(prism_set, {"CmuxRemote", "CmuxUpdater"})
            self.assertEqual(selected_file.read_text(encoding="utf-8"), "")
            self.assertEqual(gh_calls[0], 0)
            self.assertEqual([m for m, _, _ in srv.requests], ["POST", "GET", "GET"])

            # Changing CmuxUpdater's input key invalidates ONLY CmuxUpdater (CmuxRemote still hits L1).
            keys_v2 = {"CmuxRemote": "a" * 64, "CmuxUpdater": "c" * 64}
            keys_file.write_text(json.dumps(keys_v2), encoding="utf-8")
            selected_file.write_text("CmuxRemote\nCmuxUpdater\n", encoding="utf-8")
            srv.requests.clear()
            reused2, prism_set2 = rpr.apply_with_prism(
                selected_file,
                keys_file,
                lambda: set(),
                repo=repo,
                env={"PRISM_DAEMON_SOCKET": str(sock_path)},
            )
            self.assertEqual(reused2, ["CmuxRemote"])
            self.assertEqual(prism_set2, {"CmuxRemote"})
            self.assertEqual(selected_file.read_text(encoding="utf-8"), "CmuxUpdater\n")
            self.assertEqual([m for m, _, _ in srv.requests], ["POST", "GET"])

    def test_partial_hit_falls_back_to_github_and_backfills_prismd(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rpr-bf-") as td:
            base = Path(td)
            repo = _init_clean_repo(base / "repo")
            sock_path = base / "prismd.sock"
            srv = _FakePrismd(sock_path)
            self.addCleanup(srv.close)

            keys_file = base / "keys.json"
            keys = {"PkgA": "1" * 64, "PkgB": "2" * 64}
            keys_file.write_text(json.dumps(keys), encoding="utf-8")
            rpr.prism_record_passes(str(sock_path), keys, ["PkgA"], repo=repo)

            selected_file = base / "selected.txt"
            selected_file.write_text("PkgA\nPkgB\n", encoding="utf-8")
            gh_calls = [0]

            def gh_lookup():
                gh_calls[0] += 1
                return {("PkgB", "2" * 64)}

            reused, prism_set = rpr.apply_with_prism(
                selected_file,
                keys_file,
                gh_lookup,
                repo=repo,
                env={"PRISM_DAEMON_SOCKET": str(sock_path)},
            )
            self.assertEqual(reused, ["PkgA", "PkgB"])
            self.assertEqual(prism_set, {"PkgA"})
            self.assertEqual(gh_calls[0], 1)

            # Second run hits BOTH PkgA and backfilled PkgB in prismd L1 with ZERO GitHub calls.
            selected_file.write_text("PkgA\nPkgB\n", encoding="utf-8")
            reused2, prism_set2 = rpr.apply_with_prism(
                selected_file,
                keys_file,
                gh_lookup,
                repo=repo,
                env={"PRISM_DAEMON_SOCKET": str(sock_path)},
            )
            self.assertEqual(reused2, ["PkgA", "PkgB"])
            self.assertEqual(prism_set2, {"PkgA", "PkgB"})
            self.assertEqual(gh_calls[0], 1)

    def test_dirty_tree_rule0_opt_outs_and_fork_pr_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rpr-r0-") as td:
            base = Path(td)
            repo = _init_clean_repo(base / "repo")
            sock_path = base / "prismd.sock"
            srv = _FakePrismd(sock_path)
            self.addCleanup(srv.close)

            # Rule #0 Yield-If-Set: explicit PRISM_DAEMON_SOCKET="" never falls through to CMUX_PRISMD_SOCKET.
            self.assertEqual(
                rpr._prism_resolve_socket({"PRISM_DAEMON_SOCKET": "", "CMUX_PRISMD_SOCKET": str(sock_path)}),
                "",
            )
            self.assertEqual(
                rpr._prism_resolve_socket({"CMUX_PRISMD_SOCKET": str(sock_path)}),
                str(sock_path),
            )
            # Opt-outs disable prismd even when socket is live.
            for env in (
                {"PRISM_DAEMON_SOCKET": str(sock_path), "CMUX_PRISMD_DISABLE": "1"},
                {"PRISM_DAEMON_SOCKET": str(sock_path), "CMUX_PRISM_DAEMON": "off"},
                {"PRISM_DAEMON_SOCKET": str(sock_path), "CMUX_PACKAGE_REUSE_NO_PRISM_CACHE": "1"},
            ):
                self.assertEqual(rpr._prism_resolve_socket(env), "")

            keys = {"PkgA": "9" * 64}
            keys_file = base / "keys.json"
            keys_file.write_text(json.dumps(keys), encoding="utf-8")

            # Fork PR refuses prismd write; read-only opt-out refuses write.
            event_path = base / "event.json"
            event_path.write_text(
                json.dumps({"pull_request": {"head": {"repo": {"full_name": "fork/cmux"}}}}),
                encoding="utf-8",
            )
            self.assertEqual(
                rpr.prism_record_passes(
                    str(sock_path),
                    keys,
                    ["PkgA"],
                    repo=repo,
                    env={
                        "GITHUB_ACTIONS": "true",
                        "GITHUB_EVENT_NAME": "pull_request",
                        "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                        "GITHUB_EVENT_PATH": str(event_path),
                    },
                ),
                0,
            )
            self.assertEqual(
                rpr.prism_record_passes(
                    str(sock_path),
                    keys,
                    ["PkgA"],
                    repo=repo,
                    env={"CMUX_PACKAGE_REUSE_PRISM_WRITE": "0"},
                ),
                0,
            )
            self.assertEqual(srv.store, {})

            # Seed clean tree first, then dirty the working tree -> both writes and reads fail closed.
            self.assertEqual(rpr.prism_record_passes(str(sock_path), keys, ["PkgA"], repo=repo), 1)
            (repo / "Package.swift").write_text("// dirty\n", encoding="utf-8")
            self.assertEqual(rpr.prism_record_passes(str(sock_path), {"PkgB": "8" * 64}, ["PkgB"], repo=repo), 0)
            selected_file = base / "selected.txt"
            selected_file.write_text("PkgA\n", encoding="utf-8")
            reused, prism_set = rpr.apply_with_prism(
                selected_file,
                keys_file,
                lambda: set(),
                repo=repo,
                env={"PRISM_DAEMON_SOCKET": str(sock_path)},
            )
            self.assertEqual(reused, [])
            self.assertEqual(prism_set, set())
            self.assertEqual(selected_file.read_text(encoding="utf-8"), "PkgA\n")

    def test_ci_stable_overlay_enables_prismd_ac_and_binds_overlay_digest(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rpr-ovl-") as td:
            base = Path(td)
            repo = _init_clean_repo(base / "repo")
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "scripts" / "ci" / "helper.sh").write_text("echo v1\n", encoding="utf-8")
            (repo / "tests" / "old.py").write_text("pass\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
            subprocess.run(
                ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "add ci"],
                check=True,
            )

            sock_path = base / "prismd.sock"
            srv = _FakePrismd(sock_path)
            self.addCleanup(srv.close)

            keys = {"CmuxRemote": "a" * 64}
            keys_file = base / "keys.json"
            keys_file.write_text(json.dumps(keys), encoding="utf-8")

            # Simulate RFD 0284 ci-stable overlay: modified scripts/ci/, untracked tests/, deleted tests/old.py.
            (repo / "scripts" / "ci" / "helper.sh").write_text("echo v2\n", encoding="utf-8")
            (repo / "tests" / "new_overlay.py").write_text("pass\n", encoding="utf-8")
            (repo / "tests" / "old.py").unlink()

            d1 = rpr._prism_repo_overlay_digest(repo)
            self.assertTrue(d1 and len(d1) == 64)

            # Record & warm hit under overlay digest.
            self.assertEqual(rpr.prism_record_passes(str(sock_path), keys, ["CmuxRemote"], repo=repo), 1)
            selected_file = base / "selected.txt"
            selected_file.write_text("CmuxRemote\n", encoding="utf-8")
            reused, prism_set = rpr.apply_with_prism(
                selected_file,
                keys_file,
                lambda: set(),
                repo=repo,
                env={"PRISM_DAEMON_SOCKET": str(sock_path)},
            )
            self.assertEqual(reused, ["CmuxRemote"])
            self.assertEqual(prism_set, {"CmuxRemote"})

            # Updating an overlaid file changes overlay_digest -> cache miss (no stale reuse!).
            (repo / "scripts" / "ci" / "helper.sh").write_text("echo v3\n", encoding="utf-8")
            d2 = rpr._prism_repo_overlay_digest(repo)
            self.assertTrue(d2 and d2 != d1)
            selected_file.write_text("CmuxRemote\n", encoding="utf-8")
            reused2, prism_set2 = rpr.apply_with_prism(
                selected_file,
                keys_file,
                lambda: set(),
                repo=repo,
                env={"PRISM_DAEMON_SOCKET": str(sock_path)},
            )
            self.assertEqual(reused2, [])
            self.assertEqual(prism_set2, set())

            # Symlink under scripts/ci/ fails closed (digest is None, writes & reads blocked).
            os.symlink(str(repo / "Package.swift"), str(repo / "scripts" / "ci" / "link.swift"))
            self.assertIsNone(rpr._prism_repo_overlay_digest(repo))
            self.assertEqual(rpr.prism_record_passes(str(sock_path), keys, ["CmuxRemote"], repo=repo), 0)
            selected_file.write_text("CmuxRemote\n", encoding="utf-8")
            reused3, prism_set3 = rpr.apply_with_prism(
                selected_file,
                keys_file,
                lambda: set(),
                repo=repo,
                env={"PRISM_DAEMON_SOCKET": str(sock_path)},
            )
            self.assertEqual(reused3, [])
            self.assertEqual(prism_set3, set())
            self.assertEqual(selected_file.read_text(encoding="utf-8"), "CmuxRemote\n")

    def test_dead_socket_fails_open(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rpr-dead-") as td:
            base = Path(td)
            repo = _init_clean_repo(base / "repo")
            dead = base / "dead.sock"
            dead.write_text("", encoding="utf-8")
            self.assertEqual(rpr._prism_resolve_socket({"PRISM_DAEMON_SOCKET": str(dead)}), "")

            keys_file = base / "keys.json"
            keys_file.write_text(json.dumps({"PkgA": "7" * 64}), encoding="utf-8")
            selected_file = base / "selected.txt"
            selected_file.write_text("PkgA\n", encoding="utf-8")
            reused, prism_set = rpr.apply_with_prism(
                selected_file,
                keys_file,
                lambda: {("PkgA", "7" * 64)},
                repo=repo,
                env={"PRISM_DAEMON_SOCKET": str(dead)},
            )
            self.assertEqual(reused, ["PkgA"])
            self.assertEqual(prism_set, set())


if __name__ == "__main__":
    unittest.main()
