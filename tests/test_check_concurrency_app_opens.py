"""check-concurrency.sh's workspace app-open rule: an NSWorkspace open that names its app, an app launch, or an open
with a configuration happens only in CmuxNextCompat/NSWorkspace+Background.swift, whose helpers refuse in a test
process (``TestProcess``). cmux#73000 gated openInBackground and its siblings after a `swift test` run left a browser
window on a CI Mac; its review found nine more paths (Open With, the default browser link, the crash log in TextEdit,
editors, reply browsers, the terminal link opener's profile launch, the Passwords export step) that called
`open(_:withApplicationAt:configuration:)` or `openApplication(at:)` straight and skipped the gate."""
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
RULE = "NSWorkspace app open or launch outside NSWorkspace+Background.swift"

# OpenInHandlers' Open With before the fix.
NAMED_APP = """import AppKit

func openWith(_ file: URL, _ app: URL) {
    NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
}
"""
# AgentPaneEditorApps' shape: an injected workspace, not `.shared`.
INJECTED = """import AppKit

final class Editors {
    private let workspace: NSWorkspace
    init(workspace: NSWorkspace = .shared) { self.workspace = workspace }
    func open(_ url: URL, withApplicationAt app: URL) {
        workspace.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}
"""
# AppFileExplorerEffects' awaited open.
AWAITED = """import AppKit

func open(_ item: URL, with app: URL) async throws {
    let configuration = NSWorkspace.OpenConfiguration()
    _ = try await NSWorkspace.shared.open([item], withApplicationAt: app, configuration: configuration)
}
"""
# The same call split over lines is still one call, reported where it starts.
SPLIT = """import AppKit

func open(_ item: URL, with app: URL) {
    NSWorkspace.shared.open(
        [item],
        withApplicationAt: app,
        configuration: NSWorkspace.OpenConfiguration())
}
"""
# TerminalLinkOpenControl's profile launch and Now Playing's, with a completion handler.
LAUNCH = """import AppKit

func launch(_ app: URL, arguments: [String]) {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = arguments
    NSWorkspace.shared.openApplication(at: app, configuration: configuration)
}

func launchQuietly(_ app: URL) {
    NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
}
"""
# LinkRouter's system-browser open (cubic's finding on cmux#73000): the default app, with a configuration.
DEFAULT_WITH_CONFIGURATION = """import AppKit

func openInBrowser(_ url: URL) {
    NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
}
"""
# The gated helpers, and the app's own opener protocols (no configuration: they are not NSWorkspace).
HELPERS = """import AppKit
import CmuxNextCompat

protocol BrowserApps {
    func open(_ url: URL, withApplicationAt app: URL)
}

/// Opens with `NSWorkspace.open(_:withApplicationAt:configuration:)` through the gate.
func openAll(_ url: URL, _ app: URL, _ browsers: any BrowserApps) async {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    NSWorkspace.shared.openInBackground([url], withApplicationAt: app, configuration: configuration)
    _ = await NSWorkspace.shared.openAwaitingResult([url], withApplicationAt: app, configuration: configuration)
    NSWorkspace.shared.openApplicationInBackground(at: app, configuration: configuration)
    NSWorkspace.shared.openInBackground(url)
    browsers.open(url, withApplicationAt: app)
    // NSWorkspace.shared.openApplication(at: app, configuration: configuration) is the helper's job.
}

func open(_ urls: [URL],
          withApplicationAt app: URL,
          configuration: NSWorkspace.OpenConfiguration) {
    NSWorkspace.shared.openInBackground(urls, withApplicationAt: app, configuration: configuration)
}
"""
ALLOWED = """import AppKit

func handOff(_ urls: [URL], _ app: URL) {
    // concurrency-allow: the share extension's own process, never a test; it opens the app that carries it
    NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
}
"""


def run(files, only="crash-class"):
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary) / "Package"
        root.mkdir(parents=True)
        (root / "Package.swift").write_text(MANIFEST)
        for name, text in files.items():
            (root / "Sources" / name).parent.mkdir(parents=True, exist_ok=True)
            (root / "Sources" / name).write_text(text)
        env = {key: value for key, value in os.environ.items() if key != "CHECK_CONCURRENCY_ONLY"}
        if only:
            env["CHECK_CONCURRENCY_ONLY"] = only
        return subprocess.run(["bash", str(SCRIPT), str(root)], env=env, text=True, capture_output=True, timeout=60)


class WorkspaceAppOpenRule(unittest.TestCase):
    def assert_red(self, result, *lines, path="FixtureCore/Opener.swift"):
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        for line in lines:
            self.assertIn(f"{path}:{line}: {RULE}", result.stdout)
        self.assertEqual(result.stdout.count(RULE), len(lines), result.stdout)

    def test_an_open_with_a_named_app_is_red(self):
        self.assert_red(run({"FixtureCore/Opener.swift": NAMED_APP}), 4)

    def test_an_injected_workspace_is_red(self):
        self.assert_red(run({"FixtureCore/Opener.swift": INJECTED}), 7)

    def test_an_awaited_open_is_red(self):
        self.assert_red(run({"FixtureCore/Opener.swift": AWAITED}), 5)

    def test_a_call_split_over_lines_is_red_where_it_starts(self):
        self.assert_red(run({"FixtureCore/Opener.swift": SPLIT}), 4)

    def test_an_app_launch_is_red(self):
        self.assert_red(run({"FixtureCore/Opener.swift": LAUNCH}), 6, 10)

    def test_a_default_app_open_with_a_configuration_is_red(self):
        self.assert_red(run({"FixtureCore/Opener.swift": DEFAULT_WITH_CONFIGURATION}), 4)

    def test_it_applies_in_a_ui_target_and_the_full_scan_too(self):
        self.assert_red(run({"FixtureUI/Opener.swift": NAMED_APP}), 4, path="FixtureUI/Opener.swift")
        self.assert_red(run({"FixtureCore/Opener.swift": NAMED_APP}, only=None), 4)

    def test_the_gated_helpers_and_opener_protocols_are_green(self):
        result = run({"FixtureCore/Opener.swift": HELPERS})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_the_helper_file_makes_the_calls(self):
        source = NAMED_APP + LAUNCH.replace("import AppKit\n", "") + DEFAULT_WITH_CONFIGURATION.replace("import AppKit\n", "")
        result = run({"CmuxNextCompat/NSWorkspace+Background.swift": source})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_reviewed_escape_is_green(self):
        result = run({"FixtureCore/Opener.swift": ALLOWED})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
