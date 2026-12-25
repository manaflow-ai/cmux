"""check-concurrency.sh's macOS service rule: no direct question to a macOS service that may never answer.
`SMAppService.status` is a synchronous call to a system daemon. Asked on the main thread at launch while that
daemon was stuck, it left cmux open with an empty first window for good (cmux#89074). The permission checks
(`CGPreflightScreenCaptureAccess`, `AXIsProcessTrusted`) ask such a service too. CmuxNextWakeups'
SystemServiceCall asks off the main thread and gives up after a limit."""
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
RULE = "macOS service that may never answer"


def run(source, target="FixtureCore", pending=""):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "Package.swift").write_text(MANIFEST)
        for name in ("FixtureUI", "FixtureCore"):
            (root / "Sources" / name).mkdir(parents=True)
        (root / "Sources" / target / "Asks.swift").write_text(source)
        env = dict(os.environ, CHECK_CONCURRENCY_SERVICE_PENDING=pending)
        done = subprocess.run(["bash", str(SCRIPT), str(root)], capture_output=True, text=True, env=env)
        return done.returncode, done.stdout + done.stderr


class SystemServiceRule(unittest.TestCase):
    def test_each_direct_question_fails(self):
        for call in ("SMAppService.agent(plistName: name).status == .enabled", "SMAppService.mainApp.status == .enabled",
                     "CGPreflightScreenCaptureAccess()", "AXIsProcessTrusted()", "AXIsProcessTrustedWithOptions(options)",
                     "CGRequestScreenCaptureAccess()", "CGPreflightPostEventAccess()"):
            for target in ("FixtureUI", "FixtureCore"):
                with self.subTest(call=call, target=target):
                    code, out = run(f"func asks() -> Bool {{\n    {call}\n}}\n", target)
                    self.assertEqual(code, 1, out)
                    self.assertIn(f"{target}/Asks.swift:2: ", out)
                    self.assertIn(RULE, out)

    def test_a_service_kept_under_another_name_fails(self):
        code, out = run("func asks() {\n    let item = SMAppService.loginItem(identifier: id)\n    _ = item.status\n}\n")
        self.assertEqual(code, 1, out)
        self.assertIn("Asks.swift:2: ", out)

    def test_a_question_on_the_call_passes(self):
        code, out = run("func asks() async throws -> Bool? {\n    try await call.ask({ AXIsProcessTrusted() })\n}\n")
        self.assertEqual(code, 0, out)

    def test_a_reviewed_reason_passes_and_a_comment_is_no_call(self):
        code, out = run("/// `AXIsProcessTrusted()` asks macOS.\nfunc asks() -> Bool {\n"
                        "    // concurrency-allow: every caller runs it through SystemServiceCall\n    AXIsProcessTrusted()\n}\n")
        self.assertEqual(code, 0, out)

    def test_known_ones_stay_and_one_more_fails(self):
        one = "func a() -> Bool {\n    AXIsProcessTrusted()\n}\n"
        two = one + "func b() -> Bool {\n    CGPreflightScreenCaptureAccess()\n}\n"
        self.assertEqual(run(one, pending="FixtureCore/Asks.swift=1")[0], 0)
        code, out = run(two, pending="FixtureCore/Asks.swift=1")
        self.assertEqual(code, 1, out)
        self.assertIn("is pending with 1; it now has 2", out)

    def test_fewer_than_known_is_a_note(self):
        code, out = run("func a() {}\n", pending="FixtureCore/Asks.swift=1")
        self.assertEqual(code, 0, out)
        self.assertIn("note: FixtureCore/Asks.swift asks a macOS service directly 0 time(s), pending lists 1", out)


if __name__ == "__main__":
    unittest.main()
