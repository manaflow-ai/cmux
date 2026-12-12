public import Foundation

/// The app's own cmux-tui daemon as hostd tells the phones waiting for it (T16, the cold Mac app).
///
/// On a cold launch the app starts hostd on the socket its daemon used last (`DaemonSocketMemory`) before
/// that daemon answers, so phones reach this Mac while cmux-tui still starts or restores its workspaces
/// instead of finding it offline. A phone's `daemon` channel then waits in hostd until this says `ready`,
/// and the phone hears each step (`mac-starting`, `daemon_ready.rs`). hostd that never hears a line is
/// ready from the start, as before.
public enum MobileHostDaemonReadiness: Equatable, Sendable {
    /// The app is connecting to its daemon (it may be starting it).
    case starting
    /// The daemon runs and restores its workspaces; `waitedMs` is how long so far.
    case restoring(waitedMs: UInt64)
    /// Connected: phones' requests go straight through.
    case ready
}

extension MobileHostLaunch {
    /// The `daemon` control line for `readiness`.
    public static func daemonLine(_ readiness: MobileHostDaemonReadiness) -> Data {
        switch readiness {
        case .starting: anyLine(["type": "daemon", "state": "starting"])
        case .restoring(let waitedMs): anyLine(["type": "daemon", "state": "restoring", "waited_ms": waitedMs])
        case .ready: anyLine(["type": "daemon", "state": "ready"])
        }
    }
}

extension MobileHostSupervisor {
    /// The app's daemon as phones should hear it: kept for each new hostd (sent before anything else, so a
    /// phone's first channel already waits) and sent to the running one when it changed.
    ///
    /// `serial` orders the reads: the app reads the daemon's state and counts up on the main actor, and two
    /// sends may reach this actor in either order. An older read never replaces a newer one (a stale
    /// `starting` after `ready` would hold every phone's channel until hostd's stall bound).
    public func setDaemonReadiness(_ readiness: MobileHostDaemonReadiness, serial: UInt64) {
        guard serial > daemonSerial else { return }
        daemonSerial = serial
        let line = MobileHostLaunch.daemonLine(readiness)
        guard daemonLine != line else { return }
        daemonLine = line
        process?.send(line)
    }
}
