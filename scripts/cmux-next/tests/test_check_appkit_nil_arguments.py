#!/usr/bin/env python3
"""Tests for check-appkit-nil-arguments.py: a nonnull override of an AppKit method macOS calls with nil fails (the
macOS 14.0 launch crash, ShellWindow.addChildWindow); an optional one passes, and so does the tree."""
# guard-inputs: scripts/cmux-next/check-appkit-nil-arguments.py scripts/cmux-next/check-appkit-init-traps.py
from __future__ import annotations

import base64
import importlib.util
import json
import os
import socket
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

_spec = importlib.util.spec_from_file_location(
    "appkit_nil_arguments", Path(__file__).resolve().parents[1] / "check-appkit-nil-arguments.py"
)
checker = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = checker
_spec.loader.exec_module(checker)

REL = "Packages/macOS/CmuxNext/Sources/M/W.swift"
UNCHANGED = "Packages/macOS/CmuxNext/Sources/M/Unchanged.swift"
REMOVED = "Packages/macOS/CmuxNext/Sources/M/Removed.swift"
IGNORED = "SomewhereElse.swift"
UNSAFE = "override func removeChildWindow(_ childWin: NSWindow) {}\n"
SYSTEM_PYTHON = "/usr/bin/python3"


class AppKitNilArgumentTests(unittest.TestCase):
    def test_the_macos_14_0_launch_crash_fails(self) -> None:
        crashed = """\
final class ShellWindow: NSWindow {
    override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode) {
        ChildWindowPolicy.admit(childWin, parent: self)
        super.addChildWindow(childWin, ordered: place)
    }
    override func removeChildWindow(_ childWin: NSWindow) { super.removeChildWindow(childWin) }
}
"""
        hits = checker.hits_in_source(crashed, REL)
        self.assertEqual([h.split(":")[1] for h in hits], ["2", "6"])
        self.assertIn("addChildWindow", hits[0])

    def test_modifiers_and_a_qualified_type_still_fail(self) -> None:
        source = "package final class P: NSPanel {\n    package override func addChildWindow(_ w: AppKit.NSWindow, ordered o: NSWindow.OrderingMode) {}\n}\n"
        self.assertEqual(len(checker.hits_in_source(source, REL)), 1)

    def test_an_optional_child_passes(self) -> None:
        fixed = """\
final class ShellWindow: NSWindow {
    override func addChildWindow(_ childWin: NSWindow?, ordered place: NSWindow.OrderingMode) {
        guard let childWin else { return }
        super.addChildWindow(childWin, ordered: place)
    }
    override func removeChildWindow(_ childWin: NSWindow?) { guard let childWin else { return }; super.removeChildWindow(childWin) }
}
"""
        self.assertEqual(checker.hits_in_source(fixed, REL), [])

    def test_comments_strings_calls_and_a_reviewed_allow_pass(self) -> None:
        source = """\
// override func addChildWindow(_ childWin: NSWindow, ordered place: NSWindow.OrderingMode)
let text = "override func removeChildWindow(_ w: NSWindow)"
window.addChildWindow(panel, ordered: .above)
final class W: NSWindow {
    // crash-allow: this window is never key, so the text cursor accessory never adds to it
    override func removeChildWindow(_ childWin: NSWindow) { super.removeChildWindow(childWin) }
}
"""
        self.assertEqual(checker.hits_in_source(source, REL), [])

    def test_the_tree_is_clean(self) -> None:
        self.assertEqual(checker.check_root(checker.traps.ROOT, []), [])


@unittest.skipUnless(hasattr(socket, "AF_UNIX") and Path(SYSTEM_PYTHON).is_file(), "requires Unix system Python")
class WorkerVerdictTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(prefix="nil-args-", dir="/tmp")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.address = str(self.root / "worker.sock")
        self.environment = {**os.environ, checker.WORKER_SOCKET_ENV: self.address}
        self.environment["PATH"] = os.pathsep.join((os.defpath, os.environ.get("PATH", "")))
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_DEFAULT_HASH"):
            self.environment.pop(key, None)
        self.git("-c", "init.defaultObjectFormat=sha1", "init", "-q")
        for rel in checker.SCANNER_INPUTS:
            path = self.root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes((checker.traps.ROOT / rel).read_bytes())
        for rel in (REL, UNCHANGED, REMOVED, IGNORED):
            path = self.root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(UNSAFE if rel == UNCHANGED else "", encoding="utf-8")
        self.commit("base")
        (self.root / REMOVED).unlink()
        (self.root / IGNORED).write_text(UNSAFE, encoding="utf-8")
        (self.root / REL).write_text(UNSAFE, encoding="utf-8")
        self.commit("tip")

    def git(self, *args: str) -> bytes:
        return subprocess.run(
            ["git", "-C", str(self.root), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com",
             "-c", "core.hooksPath=/dev/null", *args],
            env=self.environment, check=True, capture_output=True,
        ).stdout

    def commit(self, subject: str) -> None:
        self.git("add", "-A")
        self.git("-c", "commit.gpgsign=false", "commit", "-qm", subject)

    def check(self, *flags: str, files: tuple[str, ...] = ()) -> subprocess.CompletedProcess:
        return subprocess.run(
            [SYSTEM_PYTHON, *flags, str(self.root / "scripts/cmux-next/check-appkit-nil-arguments.py"),
             "--changed-range", "HEAD^..HEAD", *files],
            env=self.environment, capture_output=True, text=True, timeout=10,
        )

    def exchange(self, reply: bytes) -> tuple[subprocess.CompletedProcess, bytes]:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(self.address)
            server.listen()
            server.settimeout(10)

            def receive() -> bytes:
                client, _ = server.accept()
                with client, client.makefile("rb") as request:
                    client.settimeout(10)
                    received = request.read()
                    client.sendall(reply)
                    return received

            try:
                with ThreadPoolExecutor(max_workers=1) as executor:
                    request = executor.submit(receive)
                    result = self.check("-ISB")
                    return result, request.result()
            finally:
                Path(self.address).unlink()

    def assert_local_finding(self, result: subprocess.CompletedProcess) -> None:
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(f"{REL}:1: override removeChildWindow", result.stdout)

    def test_exact_pass_uses_verified_scanner_and_selected_swift_blobs(self) -> None:
        result, payload = self.exchange(b"pass\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "check-appkit-nil-arguments: ok\n")
        inputs = json.loads(payload)["inputs"]
        self.assertEqual([entry["path"] for entry in inputs], sorted(checker.SCANNER_INPUTS | {REL}))
        for entry in inputs:
            path = entry["path"]
            mode, oid, _ = self.git("ls-files", "--stage", "--", path).decode().split("\t", 1)[0].split()
            self.assertEqual(entry["mode"], mode)
            self.assertEqual(entry["oid"], oid)
            self.assertEqual(base64.b64decode(entry["data"], validate=True), (self.root / path).read_bytes())

    def test_missing_and_malformed_replies_fall_back_to_local_findings(self) -> None:
        self.assert_local_finding(self.check("-ISB"))
        for reply in (b"", b"pass", b"pass\nextra", b"miss\n"):
            with self.subTest(reply=reply):
                result, _ = self.exchange(reply)
                self.assert_local_finding(result)

    def test_ineligible_invocations_fall_back_to_local_findings(self) -> None:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(self.address)
            server.listen()
            for flags in ((), ("-IB",), ("-SB",)):
                with self.subTest(flags=flags):
                    self.assert_local_finding(self.check(*flags))
            self.assert_local_finding(self.check("-ISB", files=(REL,)))
            server.setblocking(False)
            with self.assertRaises(BlockingIOError):
                server.accept()

    def test_unverifiable_inputs_are_not_sent(self) -> None:
        with mock.patch.dict(os.environ, self.environment, clear=True), mock.patch.object(checker, "REQUEST_LIMIT", 100):
            self.assertIsNone(checker.projection_request(self.root, {REL, REMOVED}, {REL}))
        path = self.root / REL
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(self.address)
            server.listen()
            path.write_text(UNSAFE + "// dirty checkout\n", encoding="utf-8")
            self.assert_local_finding(self.check("-ISB"))
            path.unlink()
            self.assertEqual(self.check("-ISB").returncode, 0)
            path.symlink_to(self.root / UNCHANGED)
            self.assert_local_finding(self.check("-ISB"))
            server.setblocking(False)
            with self.assertRaises(BlockingIOError):
                server.accept()


if __name__ == "__main__":
    unittest.main()
