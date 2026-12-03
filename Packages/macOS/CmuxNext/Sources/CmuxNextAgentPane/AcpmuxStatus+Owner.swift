import Foundation

/// Whose daemon an `_acpmux/status` describes: the acpmux home it serves, and the app launch it
/// follows.
nonisolated extension AcpmuxStatus {
    /// The app launch a daemon follows (`supervisor.ownerApp`, acpmux `daemon/supervision.rs`): the
    /// one that started it, or the same app relaunched, by pid; `gone` once it exited. Another
    /// launch of the app leaves a newer launch's daemon alone (``AcpmuxPersonKey/newerLaunchOwns(_:me:)``).
    struct OwnerApp: Sendable, Equatable {
        var pid: Int32
        var gone: Bool

        init(pid: Int32, gone: Bool) {
            self.pid = pid
            self.gone = gone
        }

        /// From a status reply; nil when it names no owner app (a daemon no app started, an older daemon).
        init?(status result: [String: Any]) {
            let owner = (result["supervisor"] as? [String: Any])?["ownerApp"] as? [String: Any]
            guard let pid = owner?["pid"] as? NSNumber else { return nil }
            self.init(pid: Int32(truncating: pid), gone: owner?["gone"] as? Bool ?? false)
        }
    }

    /// Whether the daemon runs from `home`. One of another home on this app's socket (an
    /// inherited or mistyped `ACPMUX_SOCKET`) is another app's or tag's: never hand it off,
    /// stop it or use it. A daemon that does not report its home is taken at its socket's word.
    func serves(home expected: URL) -> Bool {
        guard let home, !home.isEmpty else { return true }
        func canonical(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path }
        return canonical(URL(fileURLWithPath: home, isDirectory: true)) == canonical(expected)
    }
}
