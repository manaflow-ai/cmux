@testable import CmuxNextCompat
import Testing

/// One rule says whether a process runs tests (``TestProcess``). cmux#73000's review found it copied four times
/// (external opens, the acpmux home guard, the updater log, the crash reporter), and the copies had drifted: only the
/// crash reporter's knew `CMUX_TEST_PROCESS`, `CMUX_UI_TEST_*`, `XCInjectBundle` and an injected libXCTest, and only
/// the others knew the `swift test` runners by name. Each signal is checked here with the name and the environment
/// passed in; nothing reads or changes this process's own.
struct TestProcessTests {
    /// `swift test` runs Swift Testing in `swiftpm-testing-helper` and XCTest in `xctest`.
    @Test(arguments: ["swiftpm-testing-helper", "xctest"])
    func theSwiftTestRunnersAreTestProcesses(name: String) {
        #expect(TestProcess(processName: name, environment: [:]).matches)
    }

    @Test func swiftPMRunsThePackageTestExecutableDirectlyOnLinux() {
        let runner = TestProcess(processName: "CmuxNextPackageTests.xctest", environment: [:])
        #if os(Linux)
        #expect(runner.matches)
        #else
        #expect(!runner.matches)
        #endif
        #expect(!TestProcess(processName: "CmuxNextPackageTests.xctest-helper", environment: [:]).matches)
        #expect(!TestProcess(processName: "cmux.xctest", environment: [:]).matches)
    }

    /// An app launched by a test, with only one signal set: Xcode's test host variables, XCTest's injection
    /// variables, an injected libXCTest, cmux's own marker, a UI test's variables.
    @Test(arguments: [
        ["XCTestConfigurationFilePath": "/tmp/run.xctestconfiguration"],
        ["XCTestBundlePath": "/tmp/CmuxNextAppTests.xctest"],
        ["XCTestSessionIdentifier": "1"],
        ["XCInjectBundle": "/tmp/CmuxNextAppTests.xctest"],
        ["XCInjectBundleInto": "/Applications/cmux NEXT.app/Contents/MacOS/cmux"],
        ["DYLD_INSERT_LIBRARIES": "/usr/lib/libMainThreadChecker.dylib:/Applications/Xcode.app/Contents/Developer/usr/lib/libXCTestBundleInject.dylib"],
        ["CMUX_TEST_PROCESS": "1"],
        ["CMUX_UI_TEST_MODE": "1"],
        ["CMUX_UI_TEST_FEED_URL": "http://127.0.0.1:1/appcast.xml"],
    ])
    func eachSignalAloneMarksATestProcess(environment: [String: String]) {
        #expect(TestProcess(processName: "cmux", environment: environment).matches)
    }

    /// The app is not one, nor are look-alikes: another injected library, the marker set to something else, the
    /// crash reporter's opt-in (which only the crash reporter reads).
    @Test func theAppIsNotATestProcess() {
        #expect(!TestProcess(processName: "cmux", environment: ["HOME": "/Users/someone", "PATH": "/usr/bin:/bin"]).matches)
        #expect(!TestProcess(processName: "cmux NEXT", environment: [:]).matches)
        #expect(!TestProcess(processName: "cmux", environment: ["DYLD_INSERT_LIBRARIES": "/usr/lib/libMainThreadChecker.dylib"]).matches)
        #expect(!TestProcess(processName: "cmux", environment: ["CMUX_TEST_PROCESS": "0"]).matches)
        #expect(!TestProcess(processName: "cmux", environment: ["CMUX_TEST_SENTRY_ENABLED": "1"]).matches)
        #expect(!TestProcess(processName: "cmux", environment: ["CMUX_UI_TEST": "1"]).matches)
    }

    /// This `swift test` process is one, and the external-opens gate reads the same answer.
    @Test func thisProcessIsATestProcess() {
        #expect(TestProcess.isCurrent)
        #expect(TestProcess(.processInfo).matches)
        #if canImport(AppKit)
        #expect(ExternalOpens.refusedHere == TestProcess.isCurrent)
        #endif
    }
}
