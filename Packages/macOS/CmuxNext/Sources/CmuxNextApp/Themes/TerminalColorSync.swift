import CmuxNextCompat; import CmuxNextDaemon; import CmuxNextDaemonService; import CmuxNextTerminal; import Foundation

/// Gives every daemon the app shows (``MachineRegistry/daemons``) the colors
/// the app paints terminals with, so the daemon's answers to OSC 10/11/12
/// color queries match the screen. Codex reads the background that way to
/// tint its composer row; without it the daemon answered from its own read of
/// the Ghostty config files (which never sees cmux-next's default theme or
/// its light/dark switch), or not at all when that read timed out.
///
/// It applies at once, after every Ghostty config change (theme, reload,
/// light/dark) and whenever a machine joins the registry; each
/// ``DaemonService`` sends again on every connect.
@MainActor
final class TerminalColorSync {
    private let machines: MachineRegistry
    private let colors: @MainActor () -> TerminalDefaultColors?

    /// - Parameters:
    ///   - machines: The daemons to keep in step.
    ///   - colors: The colors terminals are painted with now; nil while unknown.
    init(machines: MachineRegistry, colors: @escaping @MainActor () -> TerminalDefaultColors?) {
        self.machines = machines; self.colors = colors; observeMachines()
    }

    /// Sets the current colors on every daemon (each sends only a change).
    func apply() {
        guard let colors = colors() else { return }
        for daemon in machines.daemons where daemon.terminalDefaultColors != colors {
            daemon.terminalDefaultColors = colors
        }
    }

    private func observeMachines() {
        machinesTracking = CancellableTracking.track { apply() } onChange: { [weak self] in
            Task { @MainActor in self?.observeMachines() }
        }.registration.held
    }
    private var machinesTracking: CancellableTracking.Held? // the armed tracking above: one at a time, ends with the sync
}

extension TerminalDefaultColors {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static func hex(_ c: GhosttyThemeColors.RGB) -> String {
        String(unsafeUninitializedCapacity: 7) { b in
            b[0] = 0x23; b[1] = hexDigits[Int(c.r &>> 4)]; b[2] = hexDigits[Int(c.r & 0x0F)]
            b[3] = hexDigits[Int(c.g &>> 4)]; b[4] = hexDigits[Int(c.g & 0x0F)]; b[5] = hexDigits[Int(c.b &>> 4)]; b[6] = hexDigits[Int(c.b & 0x0F)]
            return 7
        }
    }
    /// The default colors of the applied Ghostty theme.
    init(_ theme: GhosttyThemeColors) { self.init(foreground: Self.hex(theme.foreground), background: Self.hex(theme.background), cursor: theme.cursor.map(Self.hex)) }
}
