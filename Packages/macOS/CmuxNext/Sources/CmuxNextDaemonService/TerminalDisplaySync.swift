public import CmuxNextDaemon

/// Terminal defaults follow the display to every daemon, including machines
/// added after the first terminal measured its backing pixels.
@MainActor
public final class TerminalDisplaySync {
    private let daemons: @MainActor () -> [DaemonService]
    private let colors: @MainActor () -> TerminalDefaultColors?
    private var pixels: TerminalCellPixels?

    public init(daemons: @escaping @MainActor () -> [DaemonService], colors: @escaping @MainActor () -> TerminalDefaultColors?) {
        self.daemons = daemons
        self.colors = colors
    }

    /// The first layout may happen before the app has a key window. After
    /// that, background windows on other displays must not fight the key one.
    public func record(_ cell: TerminalCellPixels, isKeyWindow: Bool) {
        guard (pixels == nil || isKeyWindow), pixels != cell else { return }
        pixels = cell
        for daemon in daemons() { daemon.cellPixels.update(cell) }
    }

    /// Keep OSC 10/11/12 replies in sync with the theme. Geometry is
    /// independent of theme availability and is also sent on first connect.
    public func apply() {
        let colors = colors()
        for daemon in daemons() {
            if let colors, daemon.terminalDefaultColors != colors { daemon.terminalDefaultColors = colors }
            if let pixels { daemon.cellPixels.update(pixels) }
        }
    }
}

/// One ordered stream of measurements per daemon. A reconnect sends the
/// latest value, even when it is identical to the previous connection's.
@MainActor
final class TerminalCellPixelsSync {
    private weak var daemon: DaemonService?
    private var current: TerminalCellPixels?
    private var pending = false
    private var pushTask: Task<Void, Never>?

    init(daemon: DaemonService) { self.daemon = daemon }

    func update(_ cell: TerminalCellPixels) {
        guard cell != current else { return }
        current = cell
        push()
    }

    func push() {
        guard current != nil, daemon?.connection != nil else { return }
        pending = true
        guard pushTask == nil else { return }
        pushTask = Task { [weak self] in
            while let self, pending {
                pending = false
                guard let daemon, daemon.connection != nil, let cell = current else { break }
                await daemon.run("set-cell-pixels") {
                    _ = try await $0.request(SetCellPixelsRequest(widthPx: cell.widthPx, heightPx: cell.heightPx))
                }
            }
            self?.pushTask = nil
        }
    }
}
