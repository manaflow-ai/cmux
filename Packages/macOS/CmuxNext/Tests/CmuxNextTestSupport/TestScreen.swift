import AppKit
import Foundation

/// Whether tests that need a screen run in this process. The one condition of every such trait:
/// `.enabled("no screen: WHY") { await TestScreen.testsRun }`. The trait stays an `.enabled` with a comment that names
/// the screen, because `scripts/ci/display_suites.py` finds the suites for the display steps by it.
///
/// Without a screen the tests are skipped, unless the job says that one is expected: then they run and fail, so a job
/// that is there to run them never stays green while it tests nothing.
public enum TestScreen {
    /// Set to 1 where a screen is expected: `CMUX_TEST_REQUIRE_GUI` by the `cmux-next swift test` job of the base
    /// branch, `CMUX_CI_DISPLAY_ROUTED` by a display step (`cmux-ci run --display`).
    public nonisolated static let expectedKeys = ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"]

    /// The rule, apart from the machine it runs on.
    public nonisolated static func testsRun(screens: Int, environment: [String: String]) -> Bool {
        screens > 0 || expectedKeys.contains { environment[$0] == "1" }
    }

    @MainActor public static var testsRun: Bool {
        testsRun(screens: NSScreen.screens.count, environment: ProcessInfo.processInfo.environment)
    }
}
