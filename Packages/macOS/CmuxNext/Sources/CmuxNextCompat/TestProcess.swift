public import Foundation

/// Whether a process runs tests: the one rule every guard that keeps a test away from the person's things asks
/// (another app, ``ExternalOpens``; `~/.acpmux`; the updater log and pre-warm marker; launch times; the prompt theme
/// file; crash and hang reports). It was copied four times and the copies drifted (cmux#73000's review): only the
/// crash reporter knew `CMUX_TEST_PROCESS`, `CMUX_UI_TEST_*`, `XCInjectBundle` and an injected libXCTest, and only
/// the others knew the `swift test` runners by name.
///
/// Every signal is one only a test sets: a real launch of the app has none, whatever its build, so taking the union
/// changes nothing for the person. A guard that needs an exception keeps it on top (the crash reporter's
/// `CMUX_TEST_SENTRY_ENABLED=1`).
public nonisolated struct TestProcess: Sendable {
    /// The process's name (`ProcessInfo.processName`).
    public var processName: String
    /// The process's environment.
    public var environment: [String: String]

    /// A process named `processName` with `environment`.
    public init(processName: String, environment: [String: String]) {
        self.processName = processName
        self.environment = environment
    }

    /// `process`'s own name and environment.
    public init(_ process: ProcessInfo) {
        self.init(processName: process.processName, environment: process.environment)
    }

    /// This process's answer, read once.
    public static let isCurrent: Bool = TestProcess(.processInfo).matches

    /// Whether the name or the environment says a test runs here:
    /// - `swift test`'s runners, Swift Testing's `swiftpm-testing-helper` and XCTest's `xctest`;
    /// - Xcode's test host (`XCTestConfigurationFilePath`, `XCTestBundlePath`, `XCTestSessionIdentifier`) and XCTest's
    ///   injection into an app (`XCInjectBundle`, `XCInjectBundleInto`, libXCTest in `DYLD_INSERT_LIBRARIES`);
    /// - cmux's own marker, `CMUX_TEST_PROCESS=1`, and a UI test's `CMUX_UI_TEST_*` variables.
    public var matches: Bool {
        #if os(Linux)
        // SwiftPM runs the generated test binary directly on Linux.
        if processName.hasSuffix("PackageTests.xctest") { return true }
        #endif
        return Self.runners.contains(processName)
            || Self.xcTestVariables.contains { environment[$0] != nil }
            || environment["DYLD_INSERT_LIBRARIES"]?.contains("libXCTest") == true
            || environment["CMUX_TEST_PROCESS"] == "1"
            || environment.keys.contains { $0.hasPrefix("CMUX_UI_TEST_") }
    }

    private static let runners: Set<String> = ["swiftpm-testing-helper", "xctest"]
    private static let xcTestVariables = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier",
                                          "XCInjectBundle", "XCInjectBundleInto"]
}
