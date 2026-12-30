#!/usr/bin/env python3
"""Unit tests for standalone SwiftPM local-closure keying in reuse_package_results.py
and fail-open prismd L1 AC on ui-shell-shoot.sh --build-all (Wave 34)."""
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

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
sys.path.insert(0, str(CI))
import reuse_package_results as rpr  # noqa: E402


class _FakePrismd:
    def __init__(self, sock_path: Path) -> None:
        self.store: dict[str, bytes] = {}
        self.requests: list[tuple[str, str]] = []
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
            for ln in lines[1:]:
                if ":" in ln:
                    k, v = ln.split(":", 1)
                    hdrs[k.strip().lower()] = v.strip()
            clen = int(hdrs.get("content-length", "0"))
            while len(rest) < clen:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                rest += chunk
            body = rest[:clen]
            with self._lock:
                self.requests.append((method, path))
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


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()


def _commit(repo: Path, msg: str) -> str:
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", msg)
    return _git(repo, "rev-parse", "HEAD")


class UiShellShootPrismCacheTests(unittest.TestCase):
    def _init_swift_repo(self, repo: Path) -> None:
        (repo / "Prototypes" / "UiLayerHost" / "Sources" / "Layer").mkdir(parents=True)
        (repo / "Packages" / "Shared" / "DepA" / "Sources" / "DepA").mkdir(parents=True)
        (repo / "Packages" / "Shared" / "DepB" / "Sources" / "DepB").mkdir(parents=True)
        (repo / "cmux-next-ios" / "CmuxMobileKit" / "Sources" / "Kit").mkdir(parents=True)
        (repo / "scripts" / "ci").mkdir(parents=True)
        (repo / "docs").mkdir(parents=True)

        (repo / "Prototypes" / "UiLayerHost" / "Package.swift").write_text(
            '// swift-tools-version: 6.0\n'
            'let package = Package(\n'
            '  name: "UiLayerHost",\n'
            '  products: [\n'
            '    .executable(name: "cmux-ui-layer", targets: ["Layer"]),\n'
            '  ],\n'
            '  dependencies: [\n'
            '    .package(path: "../../Packages/Shared/DepA"),\n'
            '  ],\n'
            '  targets: [\n'
            '    .executableTarget(name: "Layer", dependencies: ["UiShellShootKit"], path: "Sources/Layer"),\n'
            '  ]\n'
            ')\n',
            encoding="utf-8",
        )
        (repo / "Prototypes" / "UiLayerHost" / "Sources" / "Layer" / "main.swift").write_text("print(1)\n", encoding="utf-8")

        (repo / "Packages" / "Shared" / "DepA" / "Package.swift").write_text(
            'let package = Package(name: "DepA", dependencies: [.package(path: "../DepB")])\n',
            encoding="utf-8",
        )
        (repo / "Packages" / "Shared" / "DepA" / "Sources" / "DepA" / "a.swift").write_text("let a = 1\n", encoding="utf-8")
        (repo / "Packages" / "Shared" / "DepB" / "Package.swift").write_text(
            'let package = Package(name: "DepB")\n',
            encoding="utf-8",
        )
        (repo / "Packages" / "Shared" / "DepB" / "Sources" / "DepB" / "b.swift").write_text("let b = 1\n", encoding="utf-8")

        (repo / "cmux-next-ios" / "CmuxMobileKit" / "Package.swift").write_text(
            'let package = Package(name: "CmuxMobileKit", dependencies: [.package(path: "../../Packages/Shared/DepB")])\n',
            encoding="utf-8",
        )
        (repo / "cmux-next-ios" / "CmuxMobileKit" / "Sources" / "Kit" / "k.swift").write_text("let k = 1\n", encoding="utf-8")

        for name in ("ui-shell-shoot.sh", "reuse_package_results.py", "ci_process_tree.py"):
            src = CI / name
            dst = repo / "scripts" / "ci" / name
            dst.write_text(src.read_text(encoding="utf-8"), encoding="utf-8")
            dst.chmod(0o755)
        (repo / "docs" / "note.md").write_text("v1\n", encoding="utf-8")
        (repo / ".gitignore").write_text(".build/\n__pycache__/\n*.pyc\n", encoding="utf-8")
        _git(repo, "init", "-q")
        _commit(repo, "init")

    def test_overlay_digest_ignores_untracked_pycache_even_without_gitignore(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="uish-pyc-") as td:
            repo = Path(td) / "repo"
            self._init_swift_repo(repo)
            (repo / ".gitignore").write_text(".build/\n", encoding="utf-8")
            _commit(repo, "strip pycache gitignore")
            self.assertEqual(rpr._prism_repo_overlay_digest(repo), "")
            pyc = repo / "scripts" / "ci" / "__pycache__" / "ci_process_tree.cpython-312.pyc"
            pyc.parent.mkdir(parents=True, exist_ok=True)
            pyc.write_bytes(b"\x00\x01bytecode")
            self.assertEqual(rpr._prism_repo_overlay_digest(repo), "")

    def test_local_swiftpm_closure_key_tracks_transitive_deps_and_fails_closed_on_escape(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="uish-clos-") as td:
            repo = Path(td) / "repo"
            self._init_swift_repo(repo)

            k_ui_1 = rpr._local_swiftpm_closure_key(repo, "Prototypes/UiLayerHost")
            k_mob_1 = rpr._local_swiftpm_closure_key(repo, "cmux-next-ios/CmuxMobileKit")
            self.assertIsNotNone(k_ui_1)
            self.assertIsNotNone(k_mob_1)
            self.assertNotEqual(k_ui_1, k_mob_1)

            # Unrelated docs/ commit preserves both closure keys.
            (repo / "docs" / "note.md").write_text("v2\n", encoding="utf-8")
            _commit(repo, "docs")
            self.assertEqual(rpr._local_swiftpm_closure_key(repo, "Prototypes/UiLayerHost"), k_ui_1)
            self.assertEqual(rpr._local_swiftpm_closure_key(repo, "cmux-next-ios/CmuxMobileKit"), k_mob_1)

            # Transitive dependency DepB change invalidates BOTH UiLayerHost and CmuxMobileKit!
            (repo / "Packages" / "Shared" / "DepB" / "Sources" / "DepB" / "b.swift").write_text("let b = 2\n", encoding="utf-8")
            _commit(repo, "edit depB")
            k_ui_2 = rpr._local_swiftpm_closure_key(repo, "Prototypes/UiLayerHost")
            k_mob_2 = rpr._local_swiftpm_closure_key(repo, "cmux-next-ios/CmuxMobileKit")
            self.assertNotEqual(k_ui_2, k_ui_1)
            self.assertNotEqual(k_mob_2, k_mob_1)

            # Direct DepA change invalidates UiLayerHost but NOT CmuxMobileKit.
            (repo / "Packages" / "Shared" / "DepA" / "Sources" / "DepA" / "a.swift").write_text("let a = 2\n", encoding="utf-8")
            _commit(repo, "edit depA")
            self.assertNotEqual(rpr._local_swiftpm_closure_key(repo, "Prototypes/UiLayerHost"), k_ui_2)
            self.assertEqual(rpr._local_swiftpm_closure_key(repo, "cmux-next-ios/CmuxMobileKit"), k_mob_2)

            # Path traversal outside repo fails closed.
            self.assertIsNone(rpr._local_swiftpm_closure_key(repo, "../outside"))
            (repo / "cmux-next-ios" / "CmuxMobileKit" / "Package.swift").write_text(
                'let package = Package(name: "CmuxMobileKit", dependencies: [.package(path: "../../../../escape")])\n',
                encoding="utf-8",
            )
            _commit(repo, "escape dep")
            self.assertIsNone(rpr._local_swiftpm_closure_key(repo, "cmux-next-ios/CmuxMobileKit"))

    def test_ui_shell_shoot_build_all_hits_prismd_across_unrelated_commits_and_overlays(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="uish-e2e-") as td:
            root = Path(td)
            repo = root / "repo"
            self._init_swift_repo(repo)
            sock = root / "p.sock"
            srv = _FakePrismd(sock)
            self.addCleanup(srv.close)

            bin_dir = root / "bin"
            bin_dir.mkdir()
            build_log = root / "swift-builds.log"
            out_bin = repo / "Prototypes" / "UiLayerHost" / ".build" / "debug"
            out_bin.mkdir(parents=True)

            fake_swift = bin_dir / "swift"
            fake_swift.write_text(
                f"""#!/usr/bin/env python3
import os, pathlib, sys
args = sys.argv[1:]
if "--version" in args:
    print("Apple Swift version 6.2")
    sys.exit(0)
if "--show-bin-path" in args:
    print({str(out_bin)!r})
    sys.exit(0)
with open({str(build_log)!r}, "a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\\n")
exe = pathlib.Path({str(out_bin)!r}) / "cmux-ui-layer"
exe.write_text("#!/bin/sh\\nexit 0\\n", encoding="utf-8")
exe.chmod(0o755)
print("Build complete! (0.10 sec)")
""",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)

            for tool, output in (
                ("xcodebuild", "Xcode 27.2\nBuild version 27B52"),
                ("xcrun", "27B52"),
                ("sw_vers", "26.0"),
            ):
                p = bin_dir / tool
                p.write_text(f"#!/usr/bin/env bash\nprintf '%s\\n' {output!r}\n", encoding="utf-8")
                p.chmod(0o755)

            env = {
                "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '/usr/bin:/bin')}",
                "HOME": str(root),
                "PRISM_DAEMON_SOCKET": str(sock),
                "CMUX_UI_SHELL_SKIP_GUARD": "1",
            }

            # 1. Cold run: invokes `swift build`, records to prismd L1 AC.
            r1 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "ui-shell-shoot.sh"), "--build-all"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual(len(build_log.read_text(encoding="utf-8").splitlines()), 1)
            self.assertEqual(len(srv.store), 1)

            # 2. Unrelated docs/ commit -> hits prismd L1 AC with 0 new swift build calls!
            (repo / "docs" / "note.md").write_text("v3\n", encoding="utf-8")
            _commit(repo, "unrelated docs")
            r2 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "ui-shell-shoot.sh"), "--build-all"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("prismd L1 AC hit", r2.stderr)
            self.assertIn('"prismd_hit": true', r2.stdout)
            self.assertEqual(len(build_log.read_text(encoding="utf-8").splitlines()), 1)

            # 3. Transitive DepB edit invalidates cache and triggers a fresh swift build.
            (repo / "Packages" / "Shared" / "DepB" / "Sources" / "DepB" / "b.swift").write_text("let b = 9\n", encoding="utf-8")
            _commit(repo, "edit depB")
            r3 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "ui-shell-shoot.sh"), "--build-all"],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertEqual(len(build_log.read_text(encoding="utf-8").splitlines()), 2)

            # 4. Different CMUX_CI_CPU_BUDGET (--jobs N), warm --skip-update (.build/workspace-state.json),
            #    and CMUX_CI_DISPLAY_ROUTED=1 MUST STILL hit the exact same headless --build-all prismd key!
            (repo / "Prototypes" / "UiLayerHost" / ".build" / "workspace-state.json").write_text("{}", encoding="utf-8")
            r4 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "ui-shell-shoot.sh"), "--build-all"],
                env={**env, "CMUX_CI_CPU_BUDGET": "10", "CMUX_CI_DISPLAY_ROUTED": "1"},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
            self.assertIn("prismd L1 AC hit", r4.stderr)
            self.assertEqual(len(build_log.read_text(encoding="utf-8").splitlines()), 2)

            # 5. Changing a compile-semantic flag (CMUX_SWIFT_TEST_DEBUG_INFO=dwarf) misses cleanly.
            r5 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "ui-shell-shoot.sh"), "--build-all"],
                env={**env, "CMUX_SWIFT_TEST_DEBUG_INFO": "dwarf"},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(r5.returncode, 0, r5.stdout + r5.stderr)
            self.assertNotIn("prismd L1 AC hit", r5.stderr)
            self.assertEqual(len(build_log.read_text(encoding="utf-8").splitlines()), 3)

    def test_ui_shell_shoot_does_not_double_seed_when_binary_module_guard_runs(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="uish-seed-") as td:
            root = Path(td)
            repo = root / "repo"
            self._init_swift_repo(repo)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            seed_log = root / "seed.log"
            out_bin = repo / "Prototypes" / "UiLayerHost" / ".build" / "debug"
            out_bin.mkdir(parents=True)
            fake_swift = bin_dir / "swift"
            fake_swift.write_text(
                f"#!/usr/bin/env python3\nimport pathlib, sys\n"
                f"if '--show-bin-path' in sys.argv: print({str(out_bin)!r}); sys.exit(0)\n"
                f"p = pathlib.Path({str(out_bin)!r}) / 'cmux-ui-layer'\n"
                f"p.write_text('#!/bin/sh\\nexit 0\\n'); p.chmod(0o755)\n"
                f"print('Build complete! (0.10 sec)')\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            (repo / "scripts" / "ci" / "swiftpm-binary-module-guard.sh").write_text(
                f'swiftpm_binary_module_guard() {{ echo "guard" >> "{seed_log}"; swiftpm_seed_binary_artifacts "$@"; }}\n'
                f'swiftpm_seed_binary_artifacts() {{ echo "seed" >> "{seed_log}"; }}\n',
                encoding="utf-8",
            )
            env = {
                "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '/usr/bin:/bin')}",
                "HOME": str(root),
                "PRISM_DAEMON_SOCKET": "",
                "CMUX_UI_SHELL_SKIP_GUARD": "0",
            }
            r = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "ui-shell-shoot.sh"), "--build-all"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(seed_log.read_text(encoding="utf-8").splitlines(), ["guard", "seed"])


    def test_ui_shell_shoot_build_all_survives_unrelated_ci_infra_overlay_churn(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="uish-scope-") as td:
            root = Path(td)
            repo = root / "repo"
            self._init_swift_repo(repo)
            (repo / "scripts" / "ci" / "swift-test-debug-info.sh").write_text("#!/bin/sh\n# v1\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "unrelated_tool.py").write_text("v = 1\n", encoding="utf-8")
            (repo / "tests").mkdir(exist_ok=True)
            (repo / "tests" / "test_unrelated.py").write_text("t = 1\n", encoding="utf-8")
            _commit(repo, "add helper scripts")

            bin_dir = root / "bin"
            bin_dir.mkdir()
            build_log = root / "builds.log"
            out_bin = repo / "Prototypes" / "UiLayerHost" / ".build" / "debug"
            out_bin.mkdir(parents=True)
            fake_swift = bin_dir / "swift"
            fake_swift.write_text(
                f"#!/usr/bin/env python3\nimport pathlib, sys\n"
                f"if sys.argv[1:2] == ['--version']: print('Swift version 6.1-fake'); sys.exit(0)\n"
                f"if '--show-bin-path' in sys.argv: print({str(out_bin)!r}); sys.exit(0)\n"
                f"with open({str(build_log)!r}, 'a', encoding='utf-8') as f: f.write(' '.join(sys.argv[1:]) + '\\n')\n"
                f"p = pathlib.Path({str(out_bin)!r}) / 'cmux-ui-layer'\n"
                f"p.write_text('#!/bin/sh\\nexit 0\\n'); p.chmod(0o755)\n"
                f"print('Build complete! (0.10 sec)')\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)

            sock_path = root / "prismd.sock"
            srv = _FakePrismd(sock_path)
            self.addCleanup(srv.close)
            env = {
                "PATH": f"{bin_dir}{os.pathsep}{os.environ.get('PATH', '/usr/bin:/bin')}",
                "HOME": str(root),
                "PRISM_DAEMON_SOCKET": str(sock_path),
                "CMUX_UI_SHELL_SKIP_GUARD": "1",
            }

            # 1. Cold run with CI_INFRA_SHA #1 unrelated overlay -> miss + record.
            (repo / "scripts" / "ci" / "unrelated_tool.py").write_text("v = 2\n", encoding="utf-8")
            (repo / "tests" / "test_unrelated.py").write_text("t = 2\n", encoding="utf-8")
            r1 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "ui-shell-shoot.sh"), "--build-all"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual(len(build_log.read_text(encoding="utf-8").splitlines()), 1)

            # 2. CI_INFRA_SHA #2 unrelated overlay churn -> MUST HIT prismd!
            (repo / "scripts" / "ci" / "unrelated_tool.py").write_text("v = 3\n", encoding="utf-8")
            (repo / "scripts" / "ci" / "brand_new_ci_helper.sh").write_text("#!/bin/sh\n", encoding="utf-8")
            (repo / "tests" / "test_unrelated.py").write_text("t = 3\n", encoding="utf-8")
            r2 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "ui-shell-shoot.sh"), "--build-all"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("prismd L1 AC hit", r2.stderr)
            self.assertEqual(len(build_log.read_text(encoding="utf-8").splitlines()), 1)

            # 3. Mutating a scoped script MUST invalidate prismd and rebuild!
            (repo / "scripts" / "ci" / "swift-test-debug-info.sh").write_text("#!/bin/sh\n# v2\n", encoding="utf-8")
            r3 = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / "ui-shell-shoot.sh"), "--build-all"],
                env=env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertNotIn("prismd L1 AC hit", r3.stderr)
            self.assertEqual(len(build_log.read_text(encoding="utf-8").splitlines()), 2)


if __name__ == "__main__":
    unittest.main()
