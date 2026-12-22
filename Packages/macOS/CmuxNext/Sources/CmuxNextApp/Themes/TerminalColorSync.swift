import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextTerminal
import Foundation

/// Observe the machine registry once for both OSC colors and Kitty cell metrics.
@MainActor
final class TerminalColorSync {
    let display: TerminalDisplaySync

    init(machines: MachineRegistry, colors: @escaping @MainActor () -> TerminalDefaultColors?) {
        display = TerminalDisplaySync(daemons: { machines.daemons }, colors: colors)
        observeMachines()
    }

    func apply() { display.apply() }

    private func observeMachines() {
        machinesTracking = CancellableTracking.track { apply() } onChange: { [weak self] in
            Task { @MainActor in self?.observeMachines() }
        }.registration.held
    }
    private var machinesTracking: CancellableTracking.Held? // the armed tracking above: one at a time, ends with the sync
}

extension TerminalDefaultColors {
    /// The default colors of the applied Ghostty theme.
    init(_ theme: GhosttyThemeColors) {
        func hex(_ color: GhosttyThemeColors.RGB) -> String { String(format: "#%02x%02x%02x", color.r, color.g, color.b) }
        self.init(foreground: hex(theme.foreground), background: hex(theme.background), cursor: theme.cursor.map(hex), palette: Dictionary(uniqueKeysWithValues: theme.palette.enumerated().map { (String($0.offset), hex($0.element)) }))
    }
}
