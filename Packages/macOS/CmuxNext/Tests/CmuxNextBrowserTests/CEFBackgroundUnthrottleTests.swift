@testable import CmuxNextBrowser
import Testing

/// An agent's or a test's copy draws its background windows; the person's app never reads the request. Chromium draws
/// nothing in a background window, so a parked copy's popovers read as "not drawn" to window shots (2026-12-09).
@Suite struct CEFBackgroundUnthrottleTests {
    private static let request = [CEFSwitches.unthrottleBackgroundKey: "1"]

    private func unthrottled(_ bundle: String, _ environment: [String: String] = request) -> Bool {
        let arguments = CEFSwitches.current(forkAPIVersion: 40, bundleIdentifier: bundle, environment: environment)
            .arguments.map { String($0.drop { $0 == "-" }) }
        return CEFSwitches.backgroundUnthrottleSwitches.allSatisfy(arguments.contains)
    }

    @Test(arguments: ["com.cmuxterm.app.nightly.side-look-1a2b3c", "com.cmuxterm.app.side-try-1a2b3c",
                      "com.cmuxterm.app.debug.tryc7013e5e03"])
    func anAgentsCopyDrawsInTheBackgroundWhenItsLauncherAsks(bundle: String) {
        #expect(unthrottled(bundle))
        #expect(!unthrottled(bundle, [:]), "a launch that does not ask keeps Chromium's throttles")
    }

    @Test(arguments: ["com.cmuxterm.app", "com.cmuxterm.app.nightly", "com.cmuxterm.app.next"])
    func thePersonsAppNeverReadsIt(bundle: String) {
        #expect(!unthrottled(bundle))
    }
}
