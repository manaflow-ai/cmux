import CmuxNextRemote
import Foundation
import Testing
@testable import CmuxNextApp

/// rs-int-19 run 3: an Install on a machine that has a cmux-tui read the machine's update check, the probe failed,
/// and the app installed the build the machine already ran over the live link, replacing the daemon that served
/// its terminals. The rule "no reinstall of the build the machine already runs" needs that check: when the probe
/// cannot be read, the Install is refused, with words the person can act on.
@Suite struct InstallCheckRefusalTests {
    /// A host whose probe fails at once: its name never resolves (`.invalid`), so ssh exits before any connection.
    func unreachableHost() throws -> SSHHost {
        try SSHHost(destination: SSHDestination(parsing: "nohost.invalid"), remoteBinary: "/nonexistent/cmux-tui")
    }

    @Test func anInstallOverACmuxTUIWhoseProbeFailedIsRefused() async throws {
        let host = try unreachableHost()
        await #expect(throws: RemoteInstallError.updateCheckFailed) {
            try await host.installCheck(installed: true, given: nil, binary: URL(fileURLWithPath: "/usr/bin/true"),
                                        environment: ProcessInfo.processInfo.environment)
        }
        #expect(RemoteStrings.installFailure(RemoteInstallError.updateCheckFailed).contains("nothing was installed"))
        #expect(RemoteInstallError.updateCheckFailed.refusedBeforeWork, "a refused Install keeps the link's state")
    }

    /// A machine with no cmux-tui has no build to read: its first install needs no check.
    @Test func aMachineWithNoCmuxTUIInstallsWithoutACheck() async throws {
        let host = try unreachableHost()
        let check = try await host.installCheck(installed: false, given: nil, binary: URL(fileURLWithPath: "/usr/bin/true"),
                                                environment: ProcessInfo.processInfo.environment)
        #expect(check == nil)
    }
}
