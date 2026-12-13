import CmuxNextRemote
import Foundation
import Testing
@testable import CmuxNextApp

/// rs-int-19 run 3: an Install on a machine that has a cmux-tui read the machine's update check, the probe failed,
/// and the app installed the build the machine already ran over the live link, replacing the daemon that served
/// its terminals. The rule "no reinstall of the build the machine already runs" needs that check: when the probe
/// cannot be read, the Install is refused, with words the person can act on. ``SSHService/install`` asks
/// ``SSHHost/installCheck(report:given:binary:environment:)`` before any work on the machine.
@Suite struct InstallCheckRefusalTests {
    /// A host whose probe fails at once: its name never resolves (`.invalid`), so ssh exits before any connection.
    func unreachableHost() throws -> SSHHost {
        try SSHHost(destination: SSHDestination(parsing: "nohost.invalid"), remoteBinary: "/nonexistent/cmux-tui")
    }

    /// The first probe's report: `app` at the path answered `remote-probe --json`.
    func found(_ app: String) throws -> SSHProbeReport {
        let probe = try RemoteProbe.decode(#"{"app":"\#(app)","version":"0.1.0","remote_protocol":7,"os":"linux","arch":"aarch64"}"#)
        return SSHProbeReport(platform: nil, binary: .installed(probe))
    }

    func check(_ report: SSHProbeReport?) async throws -> (probe: RemoteProbe, need: RemoteUpdateNeed)? {
        try await unreachableHost().installCheck(report: report, given: nil, binary: URL(fileURLWithPath: "/usr/bin/true"),
                                                 environment: ProcessInfo.processInfo.environment)
    }

    @Test func anInstallOverACmuxTUIWhoseProbeFailedIsRefused() async throws {
        let report = try found("cmux-tui")
        await #expect(throws: RemoteInstallError.updateCheckFailed) { try await check(report) }
        #expect(RemoteStrings.installFailure(RemoteInstallError.updateCheckFailed).contains("nothing was installed"))
        #expect(RemoteInstallError.updateCheckFailed.refusedBeforeWork, "a refused Install keeps the link's state")
    }

    /// No cmux-tui to read: a first install (nothing there), a binary that does not run, or another program at the
    /// path (which the app offers to replace) installs as before, with no check.
    @Test func aMachineWithNoCmuxTUIInstallsWithoutACheck() async throws {
        #expect(try await check(SSHProbeReport(platform: nil, binary: .missing))?.probe.app == nil)
        #expect(try await check(SSHProbeReport(platform: nil, binary: .unrunnable("exit 126")))?.probe.app == nil)
        #expect(try await check(try found("cmux-relay"))?.probe.app == nil)
    }
}
