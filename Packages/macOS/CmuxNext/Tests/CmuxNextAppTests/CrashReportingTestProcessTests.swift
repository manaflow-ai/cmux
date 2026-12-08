import CmuxNextCrashReporting
import Testing

/// The crash reporter asks the shared test-process rule (`TestProcess`, cmux#73000's review), process name
/// included: a `swift test` runner with no XCTest variable used to count as the app here and could start Sentry.
/// Its own opt-in stays on top: `CMUX_TEST_SENTRY_ENABLED=1` lets a test that means to send do so. The name and the
/// environment are passed in.
struct CrashReportingTestProcessTests {
    private func policy(_ environment: [String: String], processName: String) -> CrashReportingPolicy {
        CrashReportingPolicy(bundleID: "com.cmuxterm.app.nightly", shortVersion: "1.0.0", build: "1", isDebugBuild: false,
                             telemetryOptIn: true, managedDisablesTelemetry: false, processEnvironment: environment,
                             processName: processName)
    }

    @Test func aSwiftTestRunnerStartsNoCrashReporter() {
        #expect(!policy([:], processName: "swiftpm-testing-helper").shouldStart)
        #expect(!policy([:], processName: "xctest").shouldStart)
        #expect(policy([:], processName: "cmux").shouldStart)
    }

    @Test func theSignalsItAlreadyKnewStillCount() {
        for environment in [["CMUX_TEST_PROCESS": "1"], ["CMUX_UI_TEST_MODE": "1"], ["XCInjectBundleInto": "/x"],
                            ["DYLD_INSERT_LIBRARIES": "/x/libXCTestBundleInject.dylib"], ["XCTestBundlePath": "/x"]] {
            #expect(CrashReportingPolicy.isTestProcess(environment, processName: "cmux"), "\(environment)")
            #expect(!policy(environment, processName: "cmux").shouldStart, "\(environment)")
        }
        #expect(!CrashReportingPolicy.isTestProcess([:], processName: "cmux"))
    }

    @Test func theSentryOptInStillWins() {
        #expect(!CrashReportingPolicy.isTestProcess(["CMUX_TEST_SENTRY_ENABLED": "1"], processName: "swiftpm-testing-helper"))
        #expect(policy(["CMUX_TEST_SENTRY_ENABLED": "1", "XCTestConfigurationFilePath": "/x"], processName: "xctest").shouldStart)
    }
}
