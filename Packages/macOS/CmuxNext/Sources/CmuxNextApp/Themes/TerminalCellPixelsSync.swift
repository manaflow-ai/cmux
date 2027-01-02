import AppKit
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextTerminal
import Foundation

/// Keeps every daemon the app shows (`MachineRegistry.daemons`) in sync with
/// Ghostty's backing cell pixel size at the configured font size, so PTY
/// `TIOCGWINSZ` (`ws_xpixel`/`ws_ypixel`) and VT cell queries (`CSI 16t`,
/// Kitty graphics) report display pixels instead of the daemon's 8x16 fallback.
@MainActor
final class TerminalCellPixelsSync {
    private let machines: MachineRegistry
    private(set) var current: TerminalCellPixels?
    private var pushed: [ObjectIdentifier: (connection: ObjectIdentifier, pixels: TerminalCellPixels)] = [:]
    private var pushes: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var pending: Set<ObjectIdentifier> = []
    private var machinesTracking: CancellableTracking.Held?

    init(machines: MachineRegistry) {
        self.machines = machines
        observeMachines()
    }

    /// Records the measured cell size from `session` when it is at the configured font size.
    func noteSession(_ session: TerminalSession) {
        guard let cell = session.configuredCellPixelSize else { return }
        let pixels = TerminalCellPixels(widthPx: Int(cell.width.rounded()), heightPx: Int(cell.height.rounded()))
        record(pixels, isKeyWindow: session.surfaceView.window?.isKeyWindow == true)
    }

    /// Updates `current` when none is known yet or when the change comes from the key window,
    /// then pushes `current` to every connected daemon that has not received it on its current connection.
    func record(_ cell: TerminalCellPixels, isKeyWindow: Bool) {
        guard current == nil || isKeyWindow else { return }
        if current != cell { current = cell }
        apply()
    }

    /// Pushes `current` to every connected daemon whose current connection still needs it.
    func apply() {
        let daemons = machines.daemons
        let connections = daemons.map { ($0, $0.connection.map(ObjectIdentifier.init)) }
        guard let current else { return }
        for (daemon, connID) in connections {
            guard let connID else { continue }
            let id = ObjectIdentifier(daemon)
            if pushed[id]?.connection == connID, pushed[id]?.pixels == current { continue }
            push(daemon, id: id)
        }
    }

    private func push(_ daemon: DaemonService, id: ObjectIdentifier) {
        pending.insert(id)
        guard pushes[id] == nil else { return }
        pushes[id] = Task { [weak self, weak daemon] in
            while let self, let daemon, pending.remove(id) != nil {
                guard let conn = daemon.connection, let cell = current else { break }
                let connID = ObjectIdentifier(conn)
                let ok = await daemon.run("set-cell-pixels") {
                    _ = try await $0.request(SetCellPixelsRequest(widthPx: cell.widthPx, heightPx: cell.heightPx))
                }
                if ok { pushed[id] = (connection: connID, pixels: cell) }
            }
            self?.pushes[id] = nil
        }
    }

    private func observeMachines() {
        machinesTracking = CancellableTracking.track { apply() } onChange: { [weak self] in
            Task { @MainActor in self?.observeMachines() }
        }.registration.held
    }
}
