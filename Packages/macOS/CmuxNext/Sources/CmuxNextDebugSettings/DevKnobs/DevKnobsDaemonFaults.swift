#if DEBUG
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesignTokens
import CmuxNextWakeups
import Foundation

/// `dev.faults.set {delay_ms, fail_pct, stall, log}`: the terminal daemon's injected faults (cmux-tui,
/// DEV knobs), answered as is.
nonisolated struct DevFaultsSetRequest: DaemonRequest {
    typealias Response = CmuxNextDaemon.JSONValue
    static let command = "dev.faults.set"
    var delayMs: Int
    var failPct: Int
    var stall: Bool
    /// The daemon's log level; nil leaves it as the daemon set it.
    var log: String?
}

/// Debug Settings > Dev Knobs > Daemon in a DEV build: sends the plan's `daemon` faults to the local
/// terminal daemon when they change, and again on each new connection (the daemon holds them in memory,
/// and a restarted one starts healthy). A daemon without the verb (an older cmux-tui) answers an error,
/// which becomes ``note`` when a fault is set and is ignored when every fault is off.
@MainActor
final class DevKnobsDaemonFaults {
    struct Faults: Equatable, Sendable {
        var delayMs = 0
        var failPct = 0
        var stall = false
        var log: String?

        var isOff: Bool { delayMs == 0 && failPct == 0 && !stall && log == nil }
    }

    private let daemon: DaemonService
    private var wanted = Faults()
    private let offlineHold = QuietHold(owner: "dev-knobs.daemon-connection", delay: NoticeTiming.connectionQuiet)
    /// The connection the last send went to, and what it sent; nil after a failed send.
    private var sent: (connection: ObjectIdentifier, faults: Faults)?
    private var watch: Task<Void, Never>?
    /// Why the faults are not in effect, as a person reads it; nil when they are (or every fault is off).
    private(set) var note: String?
    /// After ``note`` changes.
    var onChange: @MainActor () -> Void = {}

    init(daemon: DaemonService) {
        self.daemon = daemon
    }

    func apply(_ faults: Faults) {
        wanted = faults
        if watch == nil {
            let daemon = daemon
            // task-owner: follows the daemon's connection for the app's life (DEV builds only); ends with the app
            watch = Task { [weak self] in
                for await _ in ObservationStream({ daemon.connection.map { ObjectIdentifier($0) } }) {
                    guard let self else { return }
                    send()
                }
            }
        }
        send()
    }

    private func send() {
        guard let connection = daemon.connection else {
            guard !wanted.isOff else {
                offlineHold.update(false, onShow: {})
                setNote(nil)
                return
            }
            offlineHold.update(true) { [weak self] in
                guard let self, self.daemon.connection == nil, !self.wanted.isOff else { return }
                self.setNote(DevKnobsStrings.noteDaemonOffline)
            }
            if case .shown = offlineHold.phase {
                setNote(DevKnobsStrings.noteDaemonOffline)
            } else {
                setNote(nil)
            }
            return
        }
        offlineHold.update(false, onShow: {})
        let id = ObjectIdentifier(connection)
        let faults = wanted
        if let sent, sent.connection == id, sent.faults == faults { return }
        sent = (id, faults)
        let request = DevFaultsSetRequest(delayMs: faults.delayMs, failPct: faults.failPct, stall: faults.stall, log: faults.log)
        // task-owner: one request with its own timeout; its answer only sets the note
        Task { [weak self] in
            do {
                _ = try await connection.request(request, timeout: .seconds(5))
                self?.setNote(nil)
            } catch {
                guard let self else { return }
                if let sent, sent.connection == id, sent.faults == faults { self.sent = nil }
                setNote(faults.isOff ? nil : DevKnobsStrings.noteDaemon(String(describing: error)))
            }
        }
    }

    private func setNote(_ text: String?) {
        guard note != text else { return }
        note = text
        onChange()
    }
}
#endif
