/// One terminal shared-sizing mode choice (value + localized Settings title).
public nonisolated struct TerminalSizingMode: Equatable, Sendable {
    public var value: String
    public var title: String

    public init(value: String, title: String) {
        self.value = value
        self.title = title
    }
}

/// This Mac's Terminal Size When Shared as Connected Devices reads and writes it (`mobile.terminalSizing`,
/// `mobile.terminalSizingOrder`): decoupled so `CmuxNextTerminal` and `CmuxNextTerminalSharing` need no settings import.
@MainActor
public protocol TerminalSizingSettings {
    /// The four modes with the Settings window's titles.
    var modes: [TerminalSizingMode] { get }
    var mode: String { get }
    var order: [String] { get }
    /// One validated write; nil leaves that key.
    func write(mode: String?, order: [String]?) async throws
}
