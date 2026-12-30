#!/usr/bin/env python3
"""Unit tests for fail-open prismd L1 Action Caching in reuse_package_results.py."""
from __future__ import annotations

import json
import multiprocessing.util
import os
import shutil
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


_RPR_TPL: Path | None = None
_GIT_ENV_ON = False
_GIT_ENV = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})


def _ensure_rpr_tpl() -> Path:
    global _RPR_TPL
    if _RPR_TPL is not None and _RPR_TPL.exists():
        return _RPR_TPL
    tpl = Path(tempfile.mkdtemp(prefix="rpr-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None, lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True), exitpriority=0
    )
    (tpl / "Package.swift").write_text("// swift\n", encoding="utf-8")
    git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(tpl), "init", "-q"], check=True, env=git_env)
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(tpl), "add", "-A"], check=True, env=git_env)
    subprocess.run(
        [
            "git",
            "-c",
            "core.hooksPath=/dev/null",
            "-C",
            str(tpl),
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "-qm",
            "init",
        ],
        check=True,
        env=git_env,
    )
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(tpl), "repack", "-adq"], check=True, env=git_env)
    _RPR_TPL = tpl
    return tpl


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV.start()
    _ensure_rpr_tpl()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV.stop()


def _init_clean_repo(path: Path) -> Path:
    shutil.copytree(_ensure_rpr_tpl(), path, dirs_exist_ok=True)
    return path


class ReusePackageResultsPrismTests(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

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


class SwiftSuitePrismCacheTests(unittest.TestCase):
    def _init_pkg_repo(self, path: Path) -> Path:
        path.mkdir(parents=True, exist_ok=True)
        (path / "Packages" / "macOS" / "CmuxPhonePush").mkdir(parents=True)
        (path / "Packages" / "macOS" / "CmuxPhonePush" / "Package.swift").write_text("// swift\n", encoding="utf-8")
        (path / "Packages" / "macOS" / "CmuxNext").mkdir(parents=True)
        (path / "Packages" / "macOS" / "CmuxNext" / "Package.swift").write_text("// swift\n", encoding="utf-8")
        (path / "webviews").mkdir(parents=True)
        (path / "webviews" / "app.ts").write_text("export const v = 1;\n", encoding="utf-8")
        (path / "cmux-tui").mkdir(parents=True)
        (path / "cmux-tui" / "Cargo.toml").write_text("[workspace]\n", encoding="utf-8")
        (path / "scripts" / "ci").mkdir(parents=True)
        (path / "scripts" / "ci" / "helper.sh").write_text("echo v1\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(path), "init", "-q"], check=True)
        subprocess.run(["git", "-C", str(path), "add", "-A"], check=True)
        subprocess.run(
            [
                "git", "-C", str(path),
                "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                "commit", "-qm", "init",
            ],
            check=True,
        )
        return path

    def test_suite_check_record_partial_hit_and_overlay_invalidation(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rpr-suite-") as td:
            base = Path(td)
            repo = self._init_pkg_repo(base / "repo")
            sock_path = base / "prismd.sock"
            srv = _FakePrismd(sock_path)
            self.addCleanup(srv.close)

            state = base / "state.json"
            env = {"PRISM_DAEMON_SOCKET": str(sock_path)}
            fake_tc = lambda _e: ["Darwin", "arm64", "Swift 6.0", "Xcode 27", "24A", "15.5"]
            fake_key = lambda _r, pkg: f"key-{pkg}-v1"

            # Cold lookup: 0 hits, writes state with concrete filters only (skips each:*).
            hits = rpr.prism_suite_check(
                repo,
                "Packages/macOS/CmuxPhonePush",
                ["SuiteA", "SuiteB", "each:Sidebar"],
                state,
                env=env,
                toolchain_probe=fake_tc,
                package_key_fn=fake_key,
            )
            self.assertEqual(hits, [])
            saved = json.loads(state.read_text(encoding="utf-8"))
            self.assertEqual(sorted(saved["digests"]), ["SuiteA", "SuiteB"])

            # Record SuiteA pass only -> partial hit on next check!
            self.assertEqual(rpr.prism_suite_record(repo, state, ["SuiteA"], env=env), 1)
            self.assertTrue(all(k.startswith("/v1/ac/ci-swift-suite/") for k in srv.store))
            srv.requests.clear()

            hits2 = rpr.prism_suite_check(
                repo,
                "Packages/macOS/CmuxPhonePush",
                ["SuiteA", "SuiteB"],
                state,
                env=env,
                toolchain_probe=fake_tc,
                package_key_fn=fake_key,
            )
            self.assertEqual(hits2, ["SuiteA"])
            self.assertEqual([m for m, _, _ in srv.requests], ["POST", "GET"])

            # Simulate RFD 0284 ci-stable overlay under scripts/ci/: clean key misses, overlay key hits after record.
            (repo / "scripts" / "ci" / "helper.sh").write_text("echo v2\n", encoding="utf-8")
            hits_ovl_cold = rpr.prism_suite_check(
                repo,
                "Packages/macOS/CmuxPhonePush",
                ["SuiteA"],
                state,
                env=env,
                toolchain_probe=fake_tc,
                package_key_fn=fake_key,
            )
            self.assertEqual(hits_ovl_cold, [])
            self.assertEqual(rpr.prism_suite_record(repo, state, ["SuiteA"], env=env), 1)
            hits_ovl_warm = rpr.prism_suite_check(
                repo,
                "Packages/macOS/CmuxPhonePush",
                ["SuiteA"],
                state,
                env=env,
                toolchain_probe=fake_tc,
                package_key_fn=fake_key,
            )
            self.assertEqual(hits_ovl_warm, ["SuiteA"])

            # Mutating repo after check blocks record (fail-closed).
            (repo / "scripts" / "ci" / "helper.sh").write_text("echo v3\n", encoding="utf-8")
            self.assertEqual(rpr.prism_suite_record(repo, state, ["SuiteB"], env=env), 0)

    def test_suite_cmuxnext_binds_webviews_and_tui_trees_and_guards_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rpr-suite-next-") as td:
            base = Path(td)
            repo = self._init_pkg_repo(base / "repo")
            sock_path = base / "prismd.sock"
            srv = _FakePrismd(sock_path)
            self.addCleanup(srv.close)

            state = base / "state.json"
            env = {"PRISM_DAEMON_SOCKET": str(sock_path)}
            fake_tc = lambda _e: ["Darwin", "arm64", "Swift 6.0", "Xcode 27", "24A", "15.5"]
            fake_key = lambda _r, pkg: f"key-{pkg}-v1"

            # Record CmuxNext Suite1 on initial webviews + cmux-tui trees.
            self.assertEqual(
                rpr.prism_suite_check(
                    repo, "Packages/macOS/CmuxNext", ["Suite1"], state,
                    env=env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                ),
                [],
            )
            self.assertEqual(rpr.prism_suite_record(repo, state, ["Suite1"], env=env), 1)
            self.assertEqual(
                rpr.prism_suite_check(
                    repo, "Packages/macOS/CmuxNext", ["Suite1"], state,
                    env=env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                ),
                ["Suite1"],
            )

            # Opt-outs & live GUI/display/retry/external-TUI/non-Packages all fail closed (0 hits).
            for bad_env in (
                {**env, "CMUX_SUITE_NO_PRISM_CACHE": "1"},
                {**env, "CMUX_SWIFT_RETRY_FAILED": "1"},
                {**env, "FULL_SUITE": "true"},
                {**env, "CMUX_TEST_REQUIRE_GUI": "1"},
                {**env, "CMUX_CI_DISPLAY_ROUTED": "1"},
                {**env, "CMUX_NEXT_TUI_TREE_PATH": "/tmp/custom-tui"},
                {"PRISM_DAEMON_SOCKET": "", "CMUX_PRISMD_SOCKET": str(sock_path)},
            ):
                self.assertEqual(
                    rpr.prism_suite_check(
                        repo, "Packages/macOS/CmuxNext", ["Suite1"], state,
                        env=bad_env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                    ),
                    [],
                    f"expected fail-closed for env={bad_env}",
                )
            self.assertEqual(
                rpr.prism_suite_check(
                    repo, "cmux-next-ios/CmuxMobileKit", ["Suite1"], state,
                    env=env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                ),
                [],
            )

            # Committing a change in cmux-tui/ invalidates CmuxNext suite key even if package_key is unchanged!
            (repo / "cmux-tui" / "Cargo.toml").write_text("[workspace]\n# changed\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(
                [
                    "git", "-C", str(repo),
                    "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                    "commit", "-qm", "touch tui",
                ],
                check=True,
            )
            self.assertEqual(
                rpr.prism_suite_check(
                    repo, "Packages/macOS/CmuxNext", ["Suite1"], state,
                    env=env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                ),
                [],
            )


    def test_overlay_scope_survives_unrelated_churn_invalidates_scoped_and_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="rpr-scope-") as td:
            root = Path(td)
            repo = root / "repo"
            (repo / "Packages" / "Shared" / "Alpha" / "Sources").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "Packages" / "Shared" / "Alpha" / "Sources" / "a.swift").write_text("let a = 1\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "package-test-lane.sh").write_text("#!/bin/sh\n# v1\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "unrelated_a.py").write_text("x = 1\n", encoding="utf-8")
            (repo / "tests" / "test_unrelated.py").write_text("y = 1\n", encoding="utf-8")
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

            sock_path = root / "prismd.sock"
            srv = _FakePrismd(sock_path)
            self.addCleanup(srv.close)
            env = {"PRISM_DAEMON_SOCKET": str(sock_path)}
            fake_tc = lambda _e: ["Darwin", "arm64", "swift 6.0"]
            fake_key = lambda _r, _p: "pkg-key-alpha"
            state = root / "state.json"

            # Simulate CI_INFRA_SHA #1: unrelated scripts/ci and tests/ files overlaid.
            (repo / "scripts" / "ci" / "unrelated_a.py").write_text("x = 2\n", encoding="utf-8")
            (repo / "tests" / "test_unrelated.py").write_text("y = 2\n", encoding="utf-8")
            self.assertEqual(
                rpr.prism_suite_check(
                    repo, "Packages/Shared/Alpha", ["SuiteA"], state,
                    overlay_scope="package-test-lane", env=env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                ),
                [],
            )
            self.assertEqual(rpr.prism_suite_record(repo, state, ["SuiteA"], env=env), 1)

            # Simulate CI_INFRA_SHA #2: different unrelated overlay churn MUST still hit!
            (repo / "scripts" / "ci" / "unrelated_a.py").write_text("x = 3\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "brand_new_unrelated.py").write_text("z = 1\n", encoding="utf-8")
            (repo / "tests" / "test_unrelated.py").write_text("y = 3\n", encoding="utf-8")
            self.assertEqual(
                rpr.prism_suite_check(
                    repo, "Packages/Shared/Alpha", ["SuiteA"], state,
                    overlay_scope="package-test-lane", env=env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                ),
                ["SuiteA"],
            )

            # Unknown scope fails safe to full overlay (misses because full digest != scoped digest).
            self.assertEqual(
                rpr.prism_suite_check(
                    repo, "Packages/Shared/Alpha", ["SuiteA"], state,
                    overlay_scope="unknown-scope", env=env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                ),
                [],
            )

            # Symlink anywhere under scripts/ci (even outside scope) MUST fail closed.
            evil_link = repo / "scripts" / "ci" / "unrelated_symlink.sh"
            os.symlink("/etc/hosts", evil_link)
            self.assertIsNone(
                rpr._prism_repo_overlay_digest(
                    repo, relevant_paths=rpr._prism_scope_relevant_paths("package-test-lane")
                )
            )
            self.assertEqual(
                rpr.prism_suite_check(
                    repo, "Packages/Shared/Alpha", ["SuiteA"], state,
                    overlay_scope="package-test-lane", env=env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                ),
                [],
            )
            evil_link.unlink()

            # Mutating a scoped script MUST invalidate the prismd hit!
            (repo / "scripts" / "ci" / "package-test-lane.sh").write_text("#!/bin/sh\n# v2\n", encoding="utf-8")
            self.assertEqual(
                rpr.prism_suite_check(
                    repo, "Packages/Shared/Alpha", ["SuiteA"], state,
                    overlay_scope="package-test-lane", env=env, toolchain_probe=fake_tc, package_key_fn=fake_key,
                ),
                [],
            )

            # Package-level apply_with_prism + prism_record_passes also honor overlay_scope.
            keys_file = root / "keys.json"
            selected_file = root / "selected.txt"
            keys_file.write_text(json.dumps({"Alpha": "k1"}), encoding="utf-8")
            selected_file.write_text("Alpha\n", encoding="utf-8")
            self.assertEqual(
                rpr.prism_record_passes(
                    str(sock_path), {"Alpha": "k1"}, ["Alpha"],
                    repo=repo, env=env, overlay_scope="package-test-lane",
                ),
                1,
            )
            (repo / "scripts" / "ci" / "unrelated_a.py").write_text("x = 4\n", encoding="utf-8")
            reused, prism_reused = rpr.apply_with_prism(
                selected_file, keys_file, None, repo=repo, overlay_scope="package-test-lane", env=env,
            )
            self.assertEqual(reused, ["Alpha"])
            self.assertEqual(prism_reused, {"Alpha"})

            # Dirty source file outside overlay roots still fails closed.
            (repo / "Packages" / "Shared" / "Alpha" / "Sources" / "a.swift").write_text("let a = 2\n", encoding="utf-8")
            self.assertIsNone(
                rpr._prism_repo_overlay_digest(
                    repo, relevant_paths=rpr._prism_scope_relevant_paths("package-test-lane")
                )
            )

    def test_suite_toolchain_identity_parallel_darwin_preserves_order(self) -> None:
        responses = {
            ("swift", "--version"): subprocess.CompletedProcess(["swift", "--version"], 0, "Swift 6.1\n", ""),
            ("xcodebuild", "-version"): subprocess.CompletedProcess(["xcodebuild", "-version"], 0, "Xcode 16.3\n", ""),
            ("xcrun", "--show-sdk-build-version"): subprocess.CompletedProcess(["xcrun", "--show-sdk-build-version"], 0, "24E241\n", ""),
            ("sw_vers", "-productVersion"): subprocess.CompletedProcess(["sw_vers", "-productVersion"], 0, "15.4\n", ""),
        }

        def fake_run(cmd, **_kwargs):
            return responses[tuple(cmd)]

        with (
            mock.patch.object(rpr.platform, "system", return_value="Darwin"),
            mock.patch.object(rpr.platform, "machine", return_value="arm64"),
            mock.patch.object(rpr, "run_bounded", side_effect=fake_run),
        ):
            ident = rpr._suite_toolchain_identity({})
        self.assertEqual(ident, ["Darwin", "arm64", "Swift 6.1", "Xcode 16.3", "24E241", "15.4"])


def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_REUSE_PACKAGE_RESULTS_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    classes = []
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            methods = loader.getTestCaseNames(obj)
            if methods:
                classes.append(obj)
                for method in methods:
                    work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 2:
        return
    started = _time.monotonic()
    setup_classes = []
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        for cls in classes:
            cls.setUpClass()
            setup_classes.append(cls)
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
        for cls in reversed(setup_classes):
            try:
                cls.tearDownClass()
            finally:
                cls.doClassCleanups()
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
