"""scripts/cmux-next/check-main-thread-probes.py: no Thread.isMainThread / Thread.current in an async context.

#79947 added `#expect(Thread.isMainThread)` to an async test of a @MainActor suite; Foundation marks the property
noasync, so the Swift test target stopped compiling on feat-cmux-next until #80012. The first case is that file's
shape and must be red; the last runs the lint on this checkout's whole Packages tree, which must be clean (the
seed: no hit today). RFD 0226 (docs/rfd/0226-chrome-threading-model.md) is the model the message points to."""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/check-main-thread-probes.py"
_spec = importlib.util.spec_from_file_location("check_main_thread_probes", SCRIPT)
lint = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lint)

# SettingsBillingUsageTests.swift as #79947 (a33242977fb8) left it, trimmed: line 70's probe in an async test.
PR_79947 = """import Foundation
import Testing

@MainActor struct SettingsBillingUsageTests {
    @Test func noPlanKeepsTheCLIsAnswer() {
        #expect(Thread.isMainThread)
    }

    @Test func aSignedOutReadThroughTheAppsRunnerFailsOnTheMainActor() async throws {
        let billing = SettingsBillingUsage(cli: { cli })
        do {
            _ = try await billing.call(SettingsBillingUsage.summaryOp, params: .null)
            Issue.record("a failed read answered")
        } catch let error as PageError {
            #expect(error.code == "cloud.signed_out")
        }
        #expect(Thread.isMainThread)
    }
}
"""
PR_80012 = PR_79947.replace("        #expect(Thread.isMainThread)\n    }\n}", "        #expect(pthread_main_np() != 0)\n    }\n}")


def lines(text):
    return [line for line, _ in lint.findings(text)]


class MainThreadProbeLint(unittest.TestCase):
    def test_79947_shape_is_red_on_its_line(self):
        self.assertEqual(lines(PR_79947), [17])  # the sync test's probe on line 6 compiles and stays allowed

    def test_80012_fix_is_clean(self):
        self.assertEqual(lines(PR_80012), [])

    def test_message_names_rfd_0226(self):
        self.assertIn("RFD 0226", lint.findings(PR_79947)[0][1])

    def test_task_bodies_and_async_closures_are_async(self):
        text = """func kick() {
    Task { @MainActor in
        assert(Thread.isMainThread)
    }
    Task.detached(priority: .utility) { _ = Thread.current }
    let run: () async -> Void = { () async in _ = Thread.isMainThread }
    await withTaskGroup(of: Void.self) { group in
        group.addTask { _ = Thread.isMainThread }
    }
}
"""
        self.assertEqual(lines(text), [3, 5, 6, 8])

    def test_sync_contexts_stay_allowed(self):
        text = """final class Box {
    nonisolated deinit {
        guard Thread.isMainThread else { return }
    }
    var onMain: Bool { Thread.isMainThread }
    func takes(_ body: () async -> Void) { _ = Thread.isMainThread }
    func work() async {
        let flag = MainActor.assumeIsolated { Thread.isMainThread }
        items.forEach { _ in _ = Thread.current }
        if flag { await other() }
    }
    func log() { print("Thread.isMainThread in an async func") } // Thread.isMainThread
}
"""
        self.assertEqual(lines(text), [])

    def test_control_flow_inherits_and_accessors_count(self):
        text = """struct S {
    func go() async throws -> Bool {
        if ready {
            for item in items {
                guard Thread.isMainThread else { return false }
            }
        }
        return true
    }
    var probe: Bool {
        get async { Thread.isMainThread }
    }
    init() async {
        _ = Thread.current
    }
}
"""
        self.assertEqual(lines(text), [5, 11, 14])

    def test_allow_comment(self):
        text = "func f() async {\n    // main-thread-probe-allow: a fixture\n    _ = Thread.isMainThread\n}\n"
        self.assertEqual(lines(text), [])

    def test_cli_exits_red_on_the_79947_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "SettingsBillingUsageTests.swift"
            path.write_text(PR_79947)
            run = subprocess.run([sys.executable, "-I", str(SCRIPT), "--root", tmp, str(path)],
                                 capture_output=True, text=True, timeout=60)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn(":17: Thread.isMainThread in an async context", run.stdout)

    def test_this_tree_is_clean(self):
        run = subprocess.run([sys.executable, "-I", str(SCRIPT), "--root", str(ROOT)],
                             capture_output=True, text=True, timeout=300)
        self.assertEqual(run.returncode, 0, run.stdout[-4000:] + run.stderr)


if __name__ == "__main__":
    unittest.main()
