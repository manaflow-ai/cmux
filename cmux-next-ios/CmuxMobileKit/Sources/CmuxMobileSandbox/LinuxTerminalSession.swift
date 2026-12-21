#if os(iOS)
import CmuxMobileTerminal
import Foundation

/// The terminal tab's session for Linux on this iPhone: the guest's console, drawn by the app's own terminal
/// (Ghostty, as for a Mac's terminal). It replays the console from the boot, so the kernel's log is the
/// booting state and a tab opened later shows what came before; typed keys go to the console's shell and the
/// tab's grid becomes the shell's window size.
@MainActor
public final class LinuxTerminalSession: TerminalSession {
    public let programName = "sh"
    public private(set) var isAlternateScreen = false

    private let machine: LinuxMachine
    private let id = UUID()
    private var handler: (@MainActor (TerminalSessionEvent) -> Void)?
    private var detector = AlternateScreenDetector()
    private var state: TerminalConnectionState = .attached

    public init(machine: LinuxMachine = .shared) {
        self.machine = machine
    }

    public var connectionState: TerminalConnectionState { state }

    public func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {
        self.handler = handler
        machine.addConsoleListener(id) { [weak self] data in self?.output(data) }
        machine.addPhaseListener(id) { [weak self] phase in self?.phaseChanged(phase) }
        machine.start()
    }

    public func send(_ bytes: Data) {
        machine.sendConsole(bytes)
    }

    public func resize(columns: Int, rows: Int) {
        machine.resize(columns: columns, rows: rows)
    }

    public func stop() {
        machine.removeConsoleListener(id)
        machine.removePhaseListener(id)
        handler = nil
    }

    private func output(_ data: Data) {
        if let active = detector.scan(data), active != isAlternateScreen {
            isAlternateScreen = active
            handler?(.output(data))
            handler?(.alternateScreen(active))
            return
        }
        handler?(.output(data))
    }

    private func phaseChanged(_ phase: LinuxMachine.Phase) {
        // The boot log is the loading state, drawn as output; only a failure changes the page (its
        // Retry restarts the machine, `GhosttyTerminalTabContent.reconnect`).
        let next: TerminalConnectionState = if case .failed(let message) = phase { .failed(message: message) } else { .attached }
        guard next != state else { return }
        state = next
        handler?(.connection(next))
        if case .ready = phase { handler?(.title("sh")) }
    }
}
#endif
