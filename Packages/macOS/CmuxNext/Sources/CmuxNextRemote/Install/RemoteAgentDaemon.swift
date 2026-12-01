import CmuxNextCompat
public import Foundation

extension SSHHost {
    /// cx-3r9mt: the connect-time update check. The machine's build facts (`remote-probe --json
    /// --build-facts`; an older cmux-tui ignores the flag and answers its plain probe, which the
    /// rule counts as older) go to the app's bundled `cmux-tui remote update-need`.
    public func updateCheck(binary: URL, environment: [String: String]) async -> (probe: RemoteProbe, need: RemoteUpdateNeed)? {
        await updateCheck(remoteBinary: remoteBinary, binary: binary, environment: environment)
    }

    /// ``updateCheck(binary:environment:)`` for another cmux-tui on the machine (the person's own
    /// `SSHHost.staticInstallBinary`). A file that is not cmux-tui (classic cmux's relay CLI at the
    /// same path) gives nil: it is never touched.
    public func updateCheck(remoteBinary: String, binary: URL, environment: [String: String]) async -> (probe: RemoteProbe, need: RemoteUpdateNeed)? {
        guard let facts = try? await SSHProcessRunner.run(
            SSHCommandLine().command(self, "\(remoteBinary) remote-probe --json --build-facts </dev/null"),
            environment: environment, deadline: .seconds(20), label: "remote-probe \(destination)"),
            facts.status == 0,
            let line = facts.stdout.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
            let probe = try? RemoteProbe.decode(String(line)), probe.app == "cmux-tui",
            let need = await probe.updateNeed(asking: binary) else { return nil }
        return (probe, need)
    }
}

/// `machine|bundled commit` pairs whose automatic update ran in this app run (cx-3r9mt): done for
/// good after a success, a skip or an offer, else not tried again before `retry(_:after:)` (a
/// build not published yet, a busy machine), so a failure is not retried on every reconnect.
public struct RemoteAutoUpdateLedger: Sendable {
    private var entries: [String: ContinuousClock.Instant?] = [:]
    public init() {}
    public func mayTry(_ key: String, now: ContinuousClock.Instant = .now) -> Bool {
        guard let entry = entries[key] else { return true }
        guard let retry = entry else { return false }
        return now >= retry
    }
    public mutating func done(_ key: String) { entries[key] = .some(nil) }
    public mutating func retry(_ key: String, after delay: Duration) { entries[key] = .some(ContinuousClock.now.advanced(by: delay)) }
}
