import Foundation
import Testing
@testable import CmuxNextDaemon

/// `exitWithProcess` reaches `server ensure` as `--exit-with-pid`; a launcher
/// that does not set it (the app's) starts an owner that outlives it.
struct DaemonLauncherExitWithTests {
    private let binary = URL(fileURLWithPath: "/nonexistent/cmux-tui")

    @Test func aHarnessOwnerIsTiedToItsProcess() throws {
        let configuration = DaemonLauncher.Configuration(binary: binary, session: "cnd-bd-test", exitWithProcess: 4242)
        let arguments = DaemonLauncher.ensureArguments(configuration)
        let flag = try #require(arguments.firstIndex(of: "--exit-with-pid"))
        #expect(arguments[flag + 1] == "4242")
    }

    @Test func anOwnerWithoutItIsNot() {
        let configuration = DaemonLauncher.Configuration(binary: binary, session: "cmux-app")
        #expect(configuration.exitWithProcess == nil)
        #expect(!DaemonLauncher.ensureArguments(configuration).contains("--exit-with-pid"))
    }

    /// Every owner a test starts ends with the test process, with no word from the test, unless it asks otherwise.
    @Test func anOwnerATestStartsNamesTheTestProcess() async {
        var configuration = DaemonLauncher.Configuration(binary: binary, session: "cnd-bd-test")
        #expect(await DaemonLauncher(configuration: configuration, environment: { [:] }).ensureEnvironment()["CMUX_TUI_TEST_OWNER"]
            == String(getpid()))
        configuration.outlivesTestProcess = true
        #expect(await DaemonLauncher(configuration: configuration, environment: { ["CMUX_TUI_TEST_OWNER": "1"] })
            .ensureEnvironment()["CMUX_TUI_TEST_OWNER"] == nil)
    }

    /// The shipped app's owner outlives it: no app name gets a test owner, and one in the app's environment is dropped.
    @Test(arguments: ["cmux", "cmux NIGHTLY", "cmux RC", "cmux STAGING", "cmux DEV", "cmux DEV my-tag", "cmux-next", ""])
    func anAppNeverNamesATestOwner(app: String) {
        let owner = DaemonOwnerEnvironment.testOwner(of: app, pid: 4242)
        #expect(owner == nil)
        let environment = DaemonOwnerEnvironment.make(from: ["CMUX_TUI_TEST_OWNER": "4242"],
                                                      configuration: .init(binary: binary, session: "cmux-app"), testOwner: owner)
        #expect(environment["CMUX_TUI_TEST_OWNER"] == nil)
    }

    @Test func aWarmTakeoverNamesTheOwnerItTakesOver() throws {
        let configuration = DaemonLauncher.Configuration(binary: binary, session: "cmux-app")
        let arguments = DaemonLauncher.ensureArguments(configuration, takeOverFrom: "4242:g7")
        let flag = try #require(arguments.firstIndex(of: "--take-over-from"))
        #expect(arguments[flag + 1] == "4242:g7")
        #expect(!DaemonLauncher.ensureArguments(configuration).contains("--take-over-from"))
    }
}
