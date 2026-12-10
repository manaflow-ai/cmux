import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// The app's daemon reaches the acpmux the app runs: on a HOME other than the account's, the daemon gets the
/// account's build home as `ACPMUX_HOME`; the usual app (HOME is the account's) gets nothing new.
struct DaemonLauncherAcpmuxHomeTests {
    private let account = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
    private let build = BuildIdentity(bundleID: "com.cmuxterm.app.nightly.side-movematrix-f0bb76", bundledTag: nil)

    @Test func aStepHomeGetsTheAccountsBuildHome() {
        let environment = DaemonLauncher.acpmuxHomeEnvironment(
            build: build, processEnvironment: ["HOME": "/tmp/step/home"], accountHome: account)
        #expect(environment["ACPMUX_HOME"] == build.acpmuxHome(userHome: account).path)
        #expect(environment["ACPMUX_HOME"]?.hasPrefix("/Users/someone/.acpmux") == true)
    }

    @Test func theAccountsOwnHomeAddsNothing() {
        #expect(DaemonLauncher.acpmuxHomeEnvironment(
            build: build, processEnvironment: ["HOME": "/Users/someone/"], accountHome: account).isEmpty)
    }

    @Test func aTestRootOrNoHomeAddsNothing() {
        #expect(DaemonLauncher.acpmuxHomeEnvironment(
            build: build, processEnvironment: ["HOME": "/tmp/x", "CMUX_NEXT_ACPMUX_ROOT": "/tmp/root"],
            accountHome: account).isEmpty)
        #expect(DaemonLauncher.acpmuxHomeEnvironment(build: build, processEnvironment: [:], accountHome: account).isEmpty)
    }
}
