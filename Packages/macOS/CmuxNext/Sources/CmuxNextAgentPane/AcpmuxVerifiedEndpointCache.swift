import Foundation
import CmuxNextCompat

/// Caches peer-verified ``AcpmuxWebEndpoint`` answers per socket path and live daemon kernel
/// process identity (`(pid, startTime)`), so repeated handshakes to the same verified daemon
/// reuse the pooled `_acpmux/status` result instead of opening a fresh unpooled
/// `cmux-next-person` Unix socket + `initialize` handshake on every lookup.
nonisolated final class AcpmuxVerifiedEndpointCache: Sendable {
    private struct Entry: Sendable {
        let executablePath: String
        let pid: Int32
        let process: AcpmuxDaemonStop.Daemon
        let endpoint: AcpmuxWebEndpoint
    }

    private let entries = Mutex<[String: Entry]>([:])

    /// Returns the previously peer-verified endpoint when `status` names the exact same live
    /// kernel process (`pid` + start time), executable path, and endpoint; nil on any mismatch.
    func cached(
        for status: AcpmuxStatus,
        environment: AcpmuxEnvironment,
        process: (Int32) -> AcpmuxDaemonStop.Daemon? = AcpmuxDaemonStop.kernelProcess(pid:)
    ) -> AcpmuxWebEndpoint? {
        guard let pid = status.pid, let statusEndpoint = try? status.endpoint() else { return nil }
        let executablePath = environment.executable.resolvingSymlinksInPath().path
        return entries.withLock { entries in
            guard let entry = entries[environment.socketPath],
                  entry.pid == pid,
                  entry.executablePath == executablePath,
                  entry.endpoint == statusEndpoint,
                  process(pid) == entry.process else {
                entries[environment.socketPath] = nil
                return nil
            }
            return entry.endpoint
        }
    }

    /// Records a peer-verified endpoint for the live daemon `pid` on `environment.socketPath`.
    func store(
        _ endpoint: AcpmuxWebEndpoint,
        pid: Int32?,
        environment: AcpmuxEnvironment,
        process: (Int32) -> AcpmuxDaemonStop.Daemon? = AcpmuxDaemonStop.kernelProcess(pid:)
    ) {
        guard let pid, let kernelProcess = process(pid) else { return }
        let executablePath = environment.executable.resolvingSymlinksInPath().path
        entries.withLock {
            $0[environment.socketPath] = Entry(
                executablePath: executablePath,
                pid: pid,
                process: kernelProcess,
                endpoint: endpoint
            )
        }
    }

    /// Drops any cached endpoint for `socketPath` (daemon handoff, restart, or peer refusal).
    func invalidate(socketPath: String) {
        entries.withLock { $0[socketPath] = nil }
    }
}
