"""check-concurrency.sh's pipe-write rule: no `fileHandleForWriting.write(` on the caller's thread.
A pipe write can wait however few the bytes (a child that never reads; a fresh pipe when the
kernel's pipe memory is used up): ProcessRunner's stdin write held the NIGHTLY main thread in
write(2) for 391 s (2026-11-09). CmuxNextCompat's PipeFeed writes on a queue of its own.

And its standard-error rule: no `FileHandle.standardError.write(` (or `standardOutput`) in main-actor
code. The app's output is a file or a pipe behind every launcher that keeps its log, and a write to it
waits like any other: NotificationCenterService.note's line held the main thread 205 ms in write(2)
under the stressed sidebar-scroll benchmark. CmuxNextCompat's OutputLines writes the lines on a queue
of its own, in order."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/check-concurrency.sh"
MANIFEST = """// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "Fixture", targets: [
    .target(name: "FixtureUI", swiftSettings: uiSwiftSettings),
    .target(name: "FixtureCore", swiftSettings: coreSwiftSettings),
])
"""
# ProcessRunner's shape before the fix: the stdin bytes written before launch, on the caller's thread.
DIRECT = """import Foundation

func feed(_ input: Pipe, _ stdin: Data) throws {
    try input.fileHandleForWriting.write(contentsOf: stdin)
    try input.fileHandleForWriting.close()
}
"""
FED = """import CmuxNextCompat
import Foundation

func feed(_ input: Pipe, _ stdin: Data) {
    let feed = PipeFeed(input.fileHandleForWriting)
    feed.write(stdin)
    feed.close()
}
"""
ALLOWED = """import Foundation

func feed(_ input: Pipe, _ stdin: Data) {
    // concurrency-allow: runs on the feed's own queue, never the caller's thread
    try? input.fileHandleForWriting.write(contentsOf: stdin)
}
"""

# The same write under another name (cmuxterm-hq#8608): PhoneProcess's shape before this change.
ALIASED = """import Foundation

func feed(_ inPipe: Pipe, _ stdin: Data) {
    let writer = inPipe.fileHandleForWriting
    try? writer.write(contentsOf: stdin)
}
"""
# MobileHostProcess's shape: the write end kept in state, written later under the lock.
STORED = """import Foundation

final class Host {
    struct State { var input: FileHandle? }
    var state = State()
    func start(_ input: Pipe) {
        state.input = input.fileHandleForWriting
    }
    func send(_ line: Data) {
        guard let input = state.input else { return }
        try? input.write(contentsOf: line)
    }
}
"""
# CloudCodexHolderPipe's shape: bound, then rebound to a property, then written through it.
REBOUND = """import Foundation

final class Holder {
    var input: FileHandle?
    func start(_ inputPipe: Pipe) {
        let writer = inputPipe.fileHandleForWriting
        self.input = writer
    }
    func send(_ line: Data) {
        try? input?.write(contentsOf: line)
    }
}
"""
# A descriptor taken from the write end and written with write(2).
DESCRIPTOR = """import Darwin
import Foundation

func feed(_ stdin: Pipe, _ bytes: [UInt8]) {
    let fd = stdin.fileHandleForWriting.fileDescriptor
    _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
}
"""
# A file (not a pipe) written in a file that binds no write end: not this rule's business.
FILE_WRITE = """import Foundation

func save(_ handle: FileHandle, _ data: Data) throws {
    try handle.write(contentsOf: data)
}
"""

# NotificationCenterService.note's shape before the fix: a line per notification, written where it arrived.
STDERR_ON_MAIN = """import Foundation

final class Notes {
    var log: [String] = []
    func note(_ line: String) {
        FileHandle.standardError.write(Data("notification note: \\(line)\\n".utf8))
        log.append(line)
    }
}
"""
STDOUT_ON_MAIN = STDERR_ON_MAIN.replace("standardError", "standardOutput")
STDERR_QUEUED = """import CmuxNextCompat

final class Notes {
    var log: [String] = []
    var output: OutputLines?
    func note(_ line: String) {
        output?.write("notification note: \\(line)")
        log.append(line)
    }
}
"""
# A command line tool's shape (CmuxNextSettingsExport): its own process, no main actor.
STDERR_IN_A_TOOL = """import Foundation

func fail(_ message: String) {
    FileHandle.standardError.write(Data("\\(message)\\n".utf8))
}
"""
STDERR_MAIN_ACTOR_IN_CORE = """import Foundation

@MainActor
func refuse(_ site: String) {
    FileHandle.standardError.write(Data("refused at \\(site)\\n".utf8))
}
"""
STDERR_OFF_MAIN_IN_UI = """import Foundation

nonisolated func sayRefused(_ what: String) {
    FileHandle.standardError.write(Data("refused \\(what)\\n".utf8))
}
"""
# NSApplication+TerminateFromRunLoop's shape: a line only a test process writes.
STDERR_ALLOWED = """import Foundation

func refuse(_ site: String) {
    // concurrency-allow: a test process only (no app runs)
    FileHandle.standardError.write(Data("NSApp.terminate refused at \\(site)\\n".utf8))
}
"""
STDERR_RULE = "standard error or output write on the main actor (use OutputLines)"


def run(files):
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary) / "Package"
        root.mkdir(parents=True)
        (root / "Package.swift").write_text(MANIFEST)
        for name, text in files.items():
            (root / "Sources" / name).parent.mkdir(parents=True, exist_ok=True)
            (root / "Sources" / name).write_text(text)
        env = {key: value for key, value in os.environ.items() if key != "CHECK_CONCURRENCY_ONLY"}
        return subprocess.run(["bash", str(SCRIPT), str(root)], env=env, text=True, capture_output=True, timeout=60)


class PipeWriteRule(unittest.TestCase):
    def test_a_direct_pipe_write_is_red_in_core_code(self):
        result = run({"FixtureCore/Feed.swift": DIRECT})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FixtureCore/Feed.swift:4: pipe write on the caller's thread (use PipeFeed)", result.stdout)

    def test_it_applies_in_a_ui_target_too(self):
        result = run({"FixtureUI/Feed.swift": DIRECT})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FixtureUI/Feed.swift:4: pipe write on the caller's thread (use PipeFeed)", result.stdout)

    def test_a_pipe_feed_is_green(self):
        result = run({"FixtureCore/Feed.swift": FED})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_reviewed_escape_is_green(self):
        result = run({"FixtureCore/Feed.swift": ALLOWED})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_an_aliased_pipe_write_is_red(self):
        result = run({"FixtureCore/Feed.swift": ALIASED})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FixtureCore/Feed.swift:5: pipe write on the caller's thread (use PipeFeed)", result.stdout)

    def test_a_stored_write_end_written_later_is_red(self):
        result = run({"FixtureUI/Host.swift": STORED})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FixtureUI/Host.swift:11: pipe write on the caller's thread (use PipeFeed)", result.stdout)

    def test_a_rebound_write_end_is_red(self):
        result = run({"FixtureCore/Holder.swift": REBOUND})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FixtureCore/Holder.swift:10: pipe write on the caller's thread (use PipeFeed)", result.stdout)

    def test_a_write_to_the_write_ends_descriptor_is_red(self):
        result = run({"FixtureCore/Feed.swift": DESCRIPTOR})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FixtureCore/Feed.swift:6: pipe write on the caller's thread (use PipeFeed)", result.stdout)

    def test_a_file_write_with_no_pipe_in_the_file_is_green(self):
        result = run({"FixtureCore/Save.swift": FILE_WRITE})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class StandardErrorWriteRule(unittest.TestCase):
    def test_a_standard_error_write_in_main_actor_code_is_red(self):
        result = run({"FixtureUI/Notes.swift": STDERR_ON_MAIN})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"FixtureUI/Notes.swift:6: {STDERR_RULE}", result.stdout)

    def test_a_standard_output_write_is_red_too(self):
        result = run({"FixtureUI/Notes.swift": STDOUT_ON_MAIN})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"FixtureUI/Notes.swift:6: {STDERR_RULE}", result.stdout)

    def test_a_main_actor_scope_in_core_code_is_red(self):
        result = run({"FixtureCore/Refuse.swift": STDERR_MAIN_ACTOR_IN_CORE})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"FixtureCore/Refuse.swift:5: {STDERR_RULE}", result.stdout)

    def test_output_lines_is_green(self):
        result = run({"FixtureUI/Notes.swift": STDERR_QUEUED})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_tools_own_standard_error_is_green(self):
        result = run({"FixtureCore/Fail.swift": STDERR_IN_A_TOOL})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_code_off_the_main_actor_in_a_ui_target_is_green(self):
        result = run({"FixtureUI/Refused.swift": STDERR_OFF_MAIN_IN_UI})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_reviewed_escape_is_green(self):
        result = run({"FixtureUI/Refuse.swift": STDERR_ALLOWED})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
